import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('FaProductConfig stock compatibility', () {
    test(
      'stock has no cloud endpoint, feature, or renamed storage namespace',
      () {
        const config = FaProductConfig.stock;
        expect(config.isStock, isTrue);
        expect(config.displayName, 'Fa');
        expect(config.cloudSyncEnabled, isFalse);
        expect(config.storageNamespace(1), isNull);
        expect(config.featureFlags, isEmpty);
        expect(config.bundledApps, isEmpty);
        expect(config.driveEndpoint, isNull);
        expect(config.sessionEndpoint, isNull);
      },
    );

    test('an explicit profile is branded even when its product id is fa', () {
      final config = FaProductConfig.fromJson(_valid(productId: 'fa'));
      expect(config.isStock, isFalse);
      expect(config.storageNamespace(1), 'fa-product:fa:schema:1');
    });
  });

  group('onDeviceModelsEnabled (gh-2556)', () {
    test('stock Fa keeps on-device models visible', () {
      expect(FaProductConfig.stock.onDeviceModelsEnabled, isTrue);
    });

    test('a branded profile hides them unless the flag is present', () {
      final withoutFlag = FaProductConfig.fromJson(_valid());
      expect(withoutFlag.isStock, isFalse);
      expect(withoutFlag.onDeviceModelsEnabled, isFalse);

      final withFlag = FaProductConfig.fromJson(
        _valid(featureFlags: const ['cloudSync', 'onDeviceModels']),
      );
      expect(withFlag.onDeviceModelsEnabled, isTrue);
    });
  });

  group('settingsHideUnavailableTools', () {
    test('stock and undeclared profiles keep unavailable tool rows', () {
      expect(FaProductConfig.stock.settingsHideUnavailableTools, isFalse);
      expect(
        FaProductConfig.fromJson(_valid()).settingsHideUnavailableTools,
        isFalse,
      );
    });

    test('the typed feature flag opts a product into filtering', () {
      final config = FaProductConfig.fromJson(
        _valid(featureFlags: const ['settingsHideUnavailableTools']),
      );
      expect(config.settingsHideUnavailableTools, isTrue);
    });
  });

  group('trajectoryEnabledByDefault', () {
    test('stock stays on while branded products opt in explicitly', () {
      expect(FaProductConfig.stock.trajectoryEnabledByDefault, isTrue);
      expect(
        FaProductConfig.fromJson(_valid()).trajectoryEnabledByDefault,
        isFalse,
      );
      expect(
        FaProductConfig.fromJson(
          _valid(featureFlags: const ['trajectory']),
        ).trajectoryEnabledByDefault,
        isTrue,
      );
    });
  });

  group('localized product labels', () {
    test('header, rail link, and rail app labels resolve per locale', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'headerLinks': [
          {
            'label': 'Docs',
            'labelI18n': {'en': 'Docs', 'ru': 'Документация'},
            'url': 'https://example.com/docs',
          },
        ],
        'rail': [
          {
            'type': 'link',
            'label': 'Docs',
            'labelI18n': {'en': 'Docs', 'ru': 'Документация'},
            'url': 'https://example.com/docs',
          },
          {
            'type': 'app',
            'id': 'pricing',
            'title': 'Pricing',
            'titleI18n': {'en': 'Pricing', 'ru': 'Тарифы'},
          },
        ],
      });

      final header = config.headerLinks.single;
      final railLink = config.railLinks.single;
      final railApp = config.rail!.whereType<FaProductRailApp>().single;
      void expectLocalized(
        String fallback,
        String Function(String? locale) resolve,
      ) {
        expect(fallback, 'Docs');
        expect(resolve('en'), 'Docs');
        expect(resolve('ru-RU'), 'Документация');
        expect(resolve('ru'), 'Документация');
      }

      expectLocalized(header.label, header.labelFor);
      expectLocalized(railLink.label, railLink.labelFor);
      expect(railApp.title, 'Pricing');
      expect(railApp.titleFor('en'), 'Pricing');
      expect(railApp.titleFor('ru'), 'Тарифы');
      expect(railApp.titleFor(null), 'Pricing');
    });

    test('scalar labels retain their legacy fallback', () {
      final header = FaProductHeaderLink(
        label: 'Docs',
        url: Uri.parse('https://example.com'),
      );
      final rail = FaProductRailLink(
        label: 'Docs',
        url: Uri.parse('https://example.com'),
      );
      const app = FaProductRailApp(appId: 'pricing', title: 'Pricing');
      expect(header.labelFor('ru'), 'Docs');
      expect(rail.labelFor('ru'), 'Docs');
      expect(app.titleFor('ru'), 'Pricing');
      expect(const FaProductRailApp(appId: 'pricing').titleFor('ru'), isNull);
    });
  });

  group('external profile validation', () {
    test(
      'parses brand, endpoint, legal and flag metadata without credentials',
      () {
        final config = FaProductConfig.fromJson(_valid());
        expect(config.productId, 'host-product');
        expect(config.displayName, 'Host Workspace');
        expect(config.brandAssets['icon192'], 'icons/icon-192.png');
        expect(config.themePackId, 'host-theme');
        expect(
          config.legalLinks['privacy'],
          Uri.parse('https://legal.example/privacy'),
        );
        expect(config.cloudSyncEnabled, isTrue);
        expect(config.storageNamespace(3), 'fa-product:host-product:schema:3');
      },
    );

    test('bundledApps is a trimmed list of product-owned JSR app ids', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'bundledApps': [' pricing ', 'keys', '', 42],
      });
      expect(config.bundledApps, ['pricing', 'keys']);
    });

    test(
      'onboarding provider and host locale defaults are public metadata',
      () {
        final config = FaProductConfig.fromJson({
          ..._valid(),
          'defaultProviderKey': 'aiin',
          'localeStorageKey': 'aiin_lang',
        });
        expect(config.defaultProviderKey, 'aiin');
        expect(config.localeStorageKey, 'aiin_lang');
        expect(
          () => FaProductConfig.fromJson({
            ..._valid(),
            'defaultProviderKey': '../provider',
          }),
          throwsFormatException,
        );
        expect(
          () => FaProductConfig.fromJson({
            ..._valid(),
            'localeStorageKey': 'invalid key',
          }),
          throwsFormatException,
        );
        expect(FaProductConfig.stock.defaultProviderKey, isNull);
        expect(FaProductConfig.stock.localeStorageKey, isNull);
      },
    );

    test('cloud remains off without the explicit flag or an endpoint', () {
      expect(
        FaProductConfig.fromJson(
          _valid(featureFlags: <Object?>[]),
        ).cloudSyncEnabled,
        isFalse,
      );
      expect(
        FaProductConfig.fromJson(
          _valid(driveEndpoint: null, sessionEndpoint: null),
        ).cloudSyncEnabled,
        isFalse,
      );
    });

    for (final invalid in <Map<String, Object?>>[
      _valid(productId: '../escape'),
      _valid(displayName: '<script>alert(1)</script>'),
      _valid(brandAssets: {'icon192': '/etc/passwd'}),
      _valid(brandAssets: {'icon192': '../secret.png'}),
      _valid(brandAssets: {'icon192': r'icons\secret.png'}),
      _valid(driveEndpoint: 'https://drive.example/#fragment'),
      _valid(apiEndpoint: 'http://api.example'),
      _valid(apiEndpoint: 'https://user:pass@api.example/v1'),
      _valid(
        legalLinks: {'privacy': 'https://user:pass@legal.example/privacy'},
      ),
      _valid(
        oauthCallback: 'https://other.example/callback',
        authEndpoint: null,
      ),
      _valid(featureFlags: <Object?>['cloudSync', 42]),
      _valid(legalLinks: {'privacy': 'javascript:alert(1)'}),
      _valid(apiKey: '[REDACTED:Sensitive-Value]'),
      _valid(
        extension: {
          'nested': {'refreshToken': 'secret'},
        },
      ),
    ]) {
      test(
        'rejects ${invalid.toString().substring(0, invalid.toString().length.clamp(0, 100))}',
        () {
          expect(
            () => FaProductConfig.fromJson(invalid),
            throwsFormatException,
          );
        },
      );
    }

    test('declarative host theme pack is public metadata, not code', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'themePackId': 'host-theme',
        'themePack': {
          'name': 'Host Theme',
          'version': '1.0.0',
          'colors': {
            'dark': {'accent': '#2E7D32'},
          },
        },
      });
      expect(config.themePack!['version'], '1.0.0');
      expect(config.themePackId, 'host-theme');
      expect(
        () => FaProductConfig.fromJson({
          ..._valid(),
          'themePackId': null,
          'themePack': {
            'name': 'Host Theme',
            'version': '1.0.0',
            'colors': <String, Object?>{},
          },
        }),
        throwsFormatException,
      );
      for (final themePack in [
        {
          'name': 'Host Theme',
          'version': '1.0.0',
          'colors': {
            'dark': {'accent': '</script><script>alert(1)</script>'},
          },
        },
        {
          'name': 'Host Theme</script><script>alert(1)</script>',
          'version': '1.0.0',
          'colors': <String, Object?>{},
        },
      ]) {
        expect(
          () => FaProductConfig.fromJson({
            ..._valid(),
            'themePackId': 'host-theme',
            'themePack': themePack,
          }),
          throwsFormatException,
        );
      }
      expect(
        () => FaProductConfig.fromJson({
          ..._valid(),
          'themePackId': 'wrong-slug',
          'themePack': {
            'name': 'Host Theme',
            'version': '1.0.0',
            'colors': <String, Object?>{},
          },
        }),
        throwsFormatException,
      );
    });

    test('schema upgrades and explicit drive aliases remain namespaced', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'storageSchemaVersion': 2,
        'driveAliases': ['/health', '/research-docs'],
      });
      expect(config.storageSchemaVersion, 2);
      expect(
        config.storageNamespace(config.storageSchemaVersion),
        'fa-product:host-product:schema:2',
      );
      expect(config.driveAliases, {'/health', '/research-docs'});
      expect(
        () =>
            FaProductConfig.fromJson({..._valid(), 'storageSchemaVersion': 0}),
        throwsFormatException,
      );
      expect(
        () => FaProductConfig.fromJson({
          ..._valid(),
          'driveAliases': ['/drive'],
        }),
        throwsFormatException,
      );
    });

    test(
      'loopback HTTP is allowed for deterministic local development only',
      () {
        final config = FaProductConfig.fromJson(
          _valid(apiEndpoint: 'http://127.0.0.1:8080/api'),
        );
        expect(config.apiEndpoint, Uri.parse('http://127.0.0.1:8080/api'));
      },
    );
  });

  group('OAuth callback and account fencing', () {
    test(
      'callback requires exact profile URI and expected non-empty state',
      () {
        final config = FaProductConfig.fromJson(_valid());
        final callback = config.oauthCallback!;
        expect(
          config.acceptsOAuthCallback(
            callback,
            expectedState: 'state-1',
            receivedState: 'state-1',
          ),
          isTrue,
        );
        expect(
          config.acceptsOAuthCallback(
            callback.replace(query: 'other=1'),
            expectedState: 'state-1',
            receivedState: 'state-1',
          ),
          isFalse,
        );
        expect(
          config.acceptsOAuthCallback(
            callback,
            expectedState: 'state-1',
            receivedState: 'forged',
          ),
          isFalse,
        );
      },
    );

    test(
      'account namespace uses immutable subject, isolates switches, hides raw ids',
      () {
        final config = FaProductConfig.fromJson(_valid());
        const a = CloudIdentity(
          tenantId: 'tenant-a',
          subject: 'subject-a',
          deviceId: 'device-a',
          authGeneration: 1,
        );
        const b = CloudIdentity(
          tenantId: 'tenant-a',
          subject: 'subject-b',
          deviceId: 'device-a',
          authGeneration: 1,
        );
        final aNamespace = config.accountNamespace(a, 1);
        expect(aNamespace, isNot(config.accountNamespace(b, 1)));
        expect(aNamespace, isNot(contains('tenant-a')));
        expect(aNamespace, isNot(contains('subject-a')));
        expect(aNamespace, config.accountNamespace(a.nextGeneration(), 1));
      },
    );

    test(
      'generation advance fences old work without moving the account cache',
      () {
        const identity = CloudIdentity(
          tenantId: 'tenant-a',
          subject: 'subject-a',
          deviceId: 'device-a',
          authGeneration: 1,
        );
        final active = identity.nextGeneration();
        expect(identity.canWriteFor(active), isFalse);
        expect(active.canWriteFor(active), isTrue);
        expect(identity.accountKey, active.accountKey);
      },
    );

    test('an email-shaped sub is a valid opaque subject (gh-2657 R1)', () {
      // Auth0/Firebase/AIN-style issuers sign `sub = <email>`; the subject
      // is opaque — emptiness and control characters stay invalid.
      const CloudIdentity(
        tenantId: 'tenant',
        subject: 'user\u0040example.com',
        deviceId: 'device',
        authGeneration: 1,
      ).validate();
    });

    test('a subject with control characters is rejected', () {
      expect(
        () => const CloudIdentity(
          tenantId: 'tenant',
          subject: 'bad\u0007subject',
          deviceId: 'device',
          authGeneration: 1,
        ).validate(),
        throwsFormatException,
      );
    });
  });

  group('hostConnection (issue #2391)', () {
    test('parses the full section: bridge, roles, slots, quota', () {
      final config = FaProductConfig.fromJson(
        _valid(featureFlags: <Object?>[], hostConnection: _hostConnection()),
      );
      final host = config.hostConnection;
      expect(host, isNotNull);
      expect(host!.name, 'Host');
      expect(host.baseUrl, Uri.parse('https://api.example/v1'));
      expect(host.sessionBridge.storage, 'localStorage');
      expect(host.sessionBridge.key, 'host_agent_session');
      expect(host.defaultModel, 'host/flash');
      expect(host.modelRoles, {
        'default': 'host/flash',
        'slow': 'host/pro',
        'smol': 'host/flash',
      });
      expect(host.mediaSlots['imageGeneration']!.model, 'host/image_gen');
      expect(host.mediaSlots['audioTts']!.model, 'host/tts');
      expect(host.quota!.status, 429);
      expect(host.quota!.errorCode, 'limit_reached');
      expect(host.quota!.url, Uri.parse('https://app.example/'));
    });

    test(
      'name defaults to displayName; empty roles and slots read as empty',
      () {
        final config = FaProductConfig.fromJson(
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(
              name: null,
              modelRoles: null,
              mediaSlots: null,
              quota: null,
            ),
          ),
        );
        expect(config.hostConnection!.name, 'Host Workspace');
        expect(config.hostConnection!.modelRoles, isEmpty);
        expect(config.hostConnection!.mediaSlots, isEmpty);
        expect(config.hostConnection!.quota, isNull);
      },
    );

    test('absent section stays null (stock and existing profiles)', () {
      expect(FaProductConfig.stock.hostConnection, isNull);
      expect(FaProductConfig.fromJson(_valid()).hostConnection, isNull);
    });

    test('parses product-owned deferred JSR custom tools', () {
      final config = FaProductConfig.fromJson(
        _valid(
          featureFlags: <Object?>[],
          customTools: [
            {
              'name': 'aiin_tools',
              'description': 'AIN account and model API',
              'module': 'assets/custom_tools/aiin_tools.js',
              'discoveryHint': 'Use for AIN balance, usage, keys and models.',
              'approvalTier': 'read',
              'parameters': {
                'type': 'object',
                'properties': {
                  'operation': {
                    'type': 'string',
                    'enum': ['get_balance', 'list_models'],
                  },
                },
                'required': ['operation'],
              },
            },
          ],
        ),
      );
      final tool = config.customTools.single;
      expect(tool.name, 'aiin_tools');
      expect(tool.module, 'assets/custom_tools/aiin_tools.js');
      expect(tool.discoveryHint, contains('AIN'));
      expect(tool.approvalTier, 'read');
      expect(tool.parameters['required'], ['operation']);
      expect(FaProductConfig.stock.customTools, isEmpty);
    });

    test('custom tools reject remote modules, bad schemas and duplicates', () {
      final valid = <String, Object?>{
        'name': 'aiin_tools',
        'description': 'AIN tools',
        'module': 'assets/custom_tools/aiin_tools.js',
        'parameters': {'type': 'object'},
      };
      for (final tools in [
        [
          {...valid, 'module': 'https://api.example/tool.js'},
        ],
        [
          {...valid, 'module': 'assets/../secret.js'},
        ],
        [
          {
            ...valid,
            'parameters': {'type': 'array'},
          },
        ],
        [valid, valid],
      ]) {
        expect(
          () => FaProductConfig.fromJson(
            _valid(featureFlags: <Object?>[], customTools: tools),
          ),
          throwsFormatException,
          reason: '$tools',
        );
      }
    });

    test('parses provider key policy and profile brightness direction', () {
      final config = FaProductConfig.fromJson(
        _valid(
          featureFlags: <Object?>[],
          providerKeys: {
            'visible': ['AIN'],
            'readOnly': ['ain'],
          },
          themeDirection: 'porcelain',
          themePicker: 'profile-brightness',
        ),
      );
      expect(config.providerKeyAllowlist, {'ain'});
      expect(config.providerKeyReadOnly, {'ain'});
      expect(config.themeDirection, 'porcelain');
      expect(config.themePickerBrightnessOnly, isTrue);
      expect(config.themePickerLocked, isFalse);
      expect(FaProductConfig.stock.providerKeyAllowlist, isEmpty);
    });

    test(
      'provider key readOnly names must be visible; direction is validated',
      () {
        for (final json in [
          _valid(
            providerKeys: {
              'visible': ['ain'],
              'readOnly': ['openrouter_api_key'],
            },
          ),
          _valid(themeDirection: 'blur'),
        ]) {
          expect(() => FaProductConfig.fromJson(json), throwsFormatException);
        }
      },
    );

    test('baseUrl must exist, be a secure endpoint, and carry no query', () {
      for (final bad in [
        _hostConnection(baseUrl: 'ftp://api.example/v1'),
        _hostConnection(baseUrl: 'api.example/v1'),
        _hostConnection(baseUrl: 'https://'),
        _hostConnection(baseUrl: 'https://other.example/v1'),
        _hostConnection(baseUrl: 'https://api.example/v1?token=x'),
        _hostConnection(baseUrl: 'https://user:pw@api.example/v1'),
        _hostConnection(baseUrl: 'https://api.example/v1#frag'),
        _hostConnection(baseUrl: 42),
      ]) {
        expect(
          () => FaProductConfig.fromJson(
            _valid(featureFlags: <Object?>[], hostConnection: bad),
          ),
          throwsFormatException,
          reason: 'baseUrl case: $bad',
        );
      }
    });

    test('apiEndpoint becomes required and pins the origin', () {
      expect(
        () => FaProductConfig.fromJson(
          _valid(
            featureFlags: <Object?>[],
            apiEndpoint: null,
            hostConnection: _hostConnection(),
          ),
        ),
        throwsFormatException,
      );
      // Loopback http is legal for development but must match apiEndpoint.
      expect(
        () => FaProductConfig.fromJson(
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(
              baseUrl: 'http://127.0.0.1:8080/v1',
            ),
          ),
        ),
        throwsFormatException,
      );
      final loopback = FaProductConfig.fromJson(
        _valid(
          featureFlags: <Object?>[],
          apiEndpoint: 'http://localhost:8080',
          hostConnection: _hostConnection(baseUrl: 'http://localhost:8080/v1'),
        ),
      );
      expect(
        loopback.hostConnection!.baseUrl,
        Uri.parse('http://localhost:8080/v1'),
      );
    });

    test('sessionBridge storage is localStorage only and keys are strict', () {
      for (final bad in [
        _hostConnection(sessionBridge: {'storage': 'cookie', 'key': 'k'}),
        _hostConnection(sessionBridge: {'storage': 'localStorage', 'key': ''}),
        _hostConnection(
          sessionBridge: {'storage': 'localStorage', 'key': 'bad key!'},
        ),
        _hostConnection(
          sessionBridge: {'storage': 'localStorage', 'key': 'x' * 65},
        ),
        _hostConnection(sessionBridge: {'storage': 'localStorage'}),
        _hostConnection(sessionBridge: {'key': 'k'}),
      ]) {
        expect(
          () => FaProductConfig.fromJson(
            _valid(featureFlags: <Object?>[], hostConnection: bad),
          ),
          throwsFormatException,
          reason: 'bridge case: $bad',
        );
      }
      final ok = FaProductConfig.fromJson(
        _valid(
          featureFlags: <Object?>[],
          hostConnection: _hostConnection(
            sessionBridge: {'storage': 'localStorage', 'key': 'A.z_9-X'},
          ),
        ),
      );
      expect(ok.hostConnection!.sessionBridge.key, 'A.z_9-X');
    });

    group('sessionAdopt (gh-2657)', () {
      test('parses the declared section', () {
        final config = FaProductConfig.fromJson(
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(
              sessionAdopt: {
                'storage': 'localStorage',
                'accessKey': 'flutter.ainAccess',
                'refreshKey': 'flutter.ainRefresh',
              },
            ),
          ),
        );
        final adopt = config.hostConnection!.sessionAdopt;
        expect(adopt, isNotNull);
        expect(adopt!.storage, 'localStorage');
        expect(adopt.accessKey, 'flutter.ainAccess');
        expect(adopt.refreshKey, 'flutter.ainRefresh');
      });

      test('absent section reads null (stock behavior byte-identical)', () {
        expect(
          FaProductConfig.fromJson(
            _valid(
              featureFlags: <Object?>[],
              hostConnection: _hostConnection(),
            ),
          ).hostConnection!.sessionAdopt,
          isNull,
        );
        expect(FaProductConfig.stock.hostConnection, isNull);
      });

      test('storage is localStorage only and keys are strict', () {
        for (final bad in [
          _hostConnection(
            sessionAdopt: {
              'storage': 'cookie',
              'accessKey': 'a',
              'refreshKey': 'r',
            },
          ),
          _hostConnection(
            sessionAdopt: {
              'storage': 'localStorage',
              'accessKey': '',
              'refreshKey': 'r',
            },
          ),
          _hostConnection(
            sessionAdopt: {
              'storage': 'localStorage',
              'accessKey': 'bad key!',
              'refreshKey': 'r',
            },
          ),
          _hostConnection(
            sessionAdopt: {
              'storage': 'localStorage',
              'accessKey': 'x' * 65,
              'refreshKey': 'r',
            },
          ),
          _hostConnection(
            sessionAdopt: {
              'storage': 'localStorage',
              'accessKey': 'a',
              'refreshKey': '',
            },
          ),
          _hostConnection(
            sessionAdopt: {'storage': 'localStorage', 'refreshKey': 'r'},
          ),
          _hostConnection(
            sessionAdopt: {'storage': 'localStorage', 'accessKey': 'a'},
          ),
          _hostConnection(sessionAdopt: {'accessKey': 'a', 'refreshKey': 'r'}),
          _hostConnection(sessionAdopt: 'localStorage'),
        ]) {
          expect(
            () => FaProductConfig.fromJson(
              _valid(featureFlags: <Object?>[], hostConnection: bad),
            ),
            throwsFormatException,
            reason: 'sessionAdopt case: $bad',
          );
        }
        final ok = FaProductConfig.fromJson(
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(
              sessionAdopt: {
                'storage': 'localStorage',
                'accessKey': 'A.z_9-X',
                'refreshKey': 'r.2',
              },
            ),
          ),
        );
        expect(ok.hostConnection!.sessionAdopt!.accessKey, 'A.z_9-X');
      });
    });

    test('defaultModel is required opaque text 1..200 chars', () {
      for (final bad in [
        _hostConnection(defaultModel: null),
        _hostConnection(defaultModel: ''),
        _hostConnection(defaultModel: 'x' * 201),
        _hostConnection(defaultModel: 'bad\nmodel'),
      ]) {
        expect(
          () => FaProductConfig.fromJson(
            _valid(featureFlags: <Object?>[], hostConnection: bad),
          ),
          throwsFormatException,
          reason: 'defaultModel case: $bad',
        );
      }
    });

    test('modelRoles keys are exactly the harness role ids', () {
      expect(
        () => FaProductConfig.fromJson(
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(
              modelRoles: {'vision': 'host/vision'},
            ),
          ),
        ),
        throwsFormatException,
      );
      final config = FaProductConfig.fromJson(
        _valid(
          featureFlags: <Object?>[],
          hostConnection: _hostConnection(
            modelRoles: {for (final role in modelRoleIds) role: 'host/$role'},
          ),
        ),
      );
      expect(
        config.hostConnection!.modelRoles.keys.toSet(),
        modelRoleIds.toSet(),
      );
    });

    test(
      'mediaSlots keys are exactly the slot ids and values are model-only',
      () {
        for (final bad in [
          _hostConnection(
            mediaSlots: {
              'screensaver': {'model': 'host/x'},
            },
          ),
          _hostConnection(mediaSlots: {'vision': 'host/flash'}),
          _hostConnection(
            mediaSlots: {
              'vision': {'model': 'host/flash', 'apiKey': 'sk-nope'},
            },
          ),
          _hostConnection(mediaSlots: {'vision': <String, Object?>{}}),
        ]) {
          expect(
            () => FaProductConfig.fromJson(
              _valid(featureFlags: <Object?>[], hostConnection: bad),
            ),
            throwsFormatException,
            reason: 'mediaSlots case: $bad',
          );
        }
        final config = FaProductConfig.fromJson(
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(
              mediaSlots: {
                for (final slot in mediaModelSlotIds)
                  slot: {'model': 'host/$slot'},
              },
            ),
          ),
        );
        expect(
          config.hostConnection!.mediaSlots.keys.toSet(),
          mediaModelSlotIds.toSet(),
        );
      },
    );

    test('audioTts slot accepts a default voice; other slots reject it', () {
      final config = FaProductConfig.fromJson(
        _valid(
          featureFlags: <Object?>[],
          hostConnection: _hostConnection(
            mediaSlots: {
              'audioTts': {
                'model': 'deepgram/flux-tts',
                'voice': 'flux-andrei-ru',
              },
              'imageGeneration': {'model': 'host/image_gen'},
            },
          ),
        ),
      );
      expect(
        config.hostConnection!.mediaSlots['audioTts']!.voice,
        'flux-andrei-ru',
      );
      expect(
        config.hostConnection!.mediaSlots['imageGeneration']!.voice,
        isNull,
      );
      for (final bad in [
        _hostConnection(
          mediaSlots: {
            'vision': {'model': 'host/flash', 'voice': 'alloy'},
          },
        ),
        _hostConnection(
          mediaSlots: {
            'audioTts': {'model': 'host/tts', 'voice': ''},
          },
        ),
        _hostConnection(
          mediaSlots: {
            'audioTts': {'model': 'host/tts', 'voice': 42},
          },
        ),
      ]) {
        expect(
          () => FaProductConfig.fromJson(
            _valid(featureFlags: <Object?>[], hostConnection: bad),
          ),
          throwsFormatException,
          reason: 'voice case: $bad',
        );
      }
    });

    test('quota fields validate; url must be HTTPS', () {
      for (final bad in [
        _hostConnection(quota: {'status': 200, 'errorCode': 'x'}),
        _hostConnection(quota: {'status': 600, 'errorCode': 'x'}),
        _hostConnection(quota: {'status': 429}),
        _hostConnection(quota: {'errorCode': 'x'}),
        _hostConnection(
          quota: {'status': 429, 'errorCode': 'x', 'url': 'http://e.com/'},
        ),
        _hostConnection(quota: {'status': 429, 'errorCode': ''}),
        _hostConnection(quota: {'status': 429, 'errorCode': 'x' * 65}),
      ]) {
        expect(
          () => FaProductConfig.fromJson(
            _valid(featureFlags: <Object?>[], hostConnection: bad),
          ),
          throwsFormatException,
          reason: 'quota case: $bad',
        );
      }
    });

    test('hostConnection conflicts with the cloudSync flag', () {
      expect(
        () => FaProductConfig.fromJson(
          _valid(
            featureFlags: ['cloudSync'],
            hostConnection: _hostConnection(),
          ),
        ),
        throwsFormatException,
      );
    });

    test(
      'providerCatalog host-only + signInUrl parse (gh-2391 addendum 4)',
      () {
        final config = FaProductConfig.fromJson(
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(),
            providerCatalog: 'host-only',
            signInUrl: 'https://app.example/app/?return=%2Fagent%2F',
          ),
        );
        expect(config.providerCatalog, 'host-only');
        expect(config.hostOnlyProviderCatalog, isTrue);
        expect(
          config.signInUrl,
          Uri.parse('https://app.example/app/?return=%2Fagent%2F'),
        );
      },
    );

    test('the fields are absent by default — stock byte-identical (REG)', () {
      expect(FaProductConfig.stock.providerCatalog, isNull);
      expect(FaProductConfig.stock.hostOnlyProviderCatalog, isFalse);
      expect(FaProductConfig.stock.signInUrl, isNull);
      expect(FaProductConfig.fromJson(_valid()).providerCatalog, isNull);
      expect(FaProductConfig.fromJson(_valid()).signInUrl, isNull);
    });

    test('providerCatalog must be host-only and requires hostConnection', () {
      for (final bad in [
        (
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(),
            providerCatalog: 'allowlist',
          ),
          'unknown catalog value',
        ),
        (
          _valid(featureFlags: <Object?>[], providerCatalog: 'host-only'),
          'no hostConnection',
        ),
        (_valid(featureFlags: <Object?>[], providerCatalog: 42), 'non-string'),
      ]) {
        expect(
          () => FaProductConfig.fromJson(bad.$1),
          throwsFormatException,
          reason: bad.$2,
        );
      }
    });

    test('channels host-only parse (gh-2391 addendum 5)', () {
      final config = FaProductConfig.fromJson(
        _valid(
          featureFlags: <Object?>[],
          hostConnection: _hostConnection(),
          channels: 'host-only',
        ),
      );
      expect(config.channels, 'host-only');
      expect(config.hostOnlyChannels, isTrue);
    });

    test('channels absent by default — stock byte-identical (REG)', () {
      expect(FaProductConfig.stock.channels, isNull);
      expect(FaProductConfig.stock.hostOnlyChannels, isFalse);
      expect(FaProductConfig.fromJson(_valid()).channels, isNull);
    });

    test('channels must be host-only and requires hostConnection', () {
      for (final bad in [
        (
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(),
            channels: 'local-only',
          ),
          'unknown channels value',
        ),
        (
          _valid(featureFlags: <Object?>[], channels: 'host-only'),
          'no hostConnection',
        ),
        (_valid(featureFlags: <Object?>[], channels: 42), 'non-string'),
      ]) {
        expect(
          () => FaProductConfig.fromJson(bad.$1),
          throwsFormatException,
          reason: bad.$2,
        );
      }
    });

    test('theme picker locked parse (gh-2391 addendum 5)', () {
      final config = FaProductConfig.fromJson(
        _valid(
          featureFlags: <Object?>[],
          hostConnection: _hostConnection(),
          themePackIdOverride: 'aiin-porcelain',
          themePicker: 'profile-locked',
        ),
      );
      expect(config.themePicker, 'profile-locked');
      expect(config.themePickerLocked, isTrue);
    });

    test('themePicker absent by default — stock byte-identical (REG)', () {
      expect(FaProductConfig.stock.themePicker, isNull);
      expect(FaProductConfig.stock.themePickerLocked, isFalse);
    });

    test('wallpaper policy defaults on and accepts an explicit opt-out', () {
      expect(FaProductConfig.stock.wallpaperEnabled, isTrue);
      expect(FaProductConfig.fromJson(_valid()).wallpaperEnabled, isTrue);
      final disabled = FaProductConfig.fromJson({
        ..._valid(),
        'wallpaperEnabled': false,
      });
      expect(disabled.wallpaperEnabled, isFalse);
      expect(
        () => FaProductConfig.fromJson({..._valid(), 'wallpaperEnabled': 'no'}),
        throwsFormatException,
      );
    });

    test('themePicker must be profile-locked and requires themePackId', () {
      for (final bad in [
        (
          _valid(featureFlags: <Object?>[], themePicker: 'free'),
          'unknown picker value',
        ),
        (
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(),
            themePicker: 'profile-locked',
          )..remove('themePackId'),
          'no themePackId',
        ),
      ]) {
        expect(
          () => FaProductConfig.fromJson(bad.$1),
          throwsFormatException,
          reason: bad.$2,
        );
      }
    });

    test('signInUrl must be HTTPS and requires hostConnection', () {
      for (final bad in [
        (
          _valid(
            featureFlags: <Object?>[],
            hostConnection: _hostConnection(),
            signInUrl: 'http://app.example/app/',
          ),
          'plain http',
        ),
        (
          _valid(featureFlags: <Object?>[], signInUrl: 'https://app.example/'),
          'no hostConnection',
        ),
      ]) {
        expect(
          () => FaProductConfig.fromJson(bad.$1),
          throwsFormatException,
          reason: bad.$2,
        );
      }
    });

    test('credential-shaped fields are rejected anywhere in the section', () {
      for (final bad in [
        _hostConnection(apiKeyValue: 'sk-hunt'),
        _hostConnection(
          mediaSlots: {
            'vision': {'model': 'host/flash', 'accessToken': 't'},
          },
        ),
      ]) {
        expect(
          () => FaProductConfig.fromJson(
            _valid(featureFlags: <Object?>[], hostConnection: bad),
          ),
          throwsFormatException,
          reason: 'credential case: $bad',
        );
      }
    });
  });

  group('agentName + host tools envelope (gh-2391 addendum 9)', () {
    test('agentName falls back to Fa and parses from the profile', () {
      expect(FaProductConfig.stock.agentName, 'Fa');
      expect(FaProductConfig.fromJson(_valid()).agentName, 'Fa');
      final config = FaProductConfig.fromJson(
        _valid()..['agentName'] = 'AIN Agent',
      );
      expect(config.agentName, 'AIN Agent');
    });

    test('agentName must be non-empty text', () {
      for (final bad in ['', '   ', 42]) {
        expect(
          () => FaProductConfig.fromJson(_valid()..['agentName'] = bad),
          throwsFormatException,
          reason: 'agentName: $bad',
        );
      }
    });

    test('a tools section with endpoint urls loads — url is not a secret', () {
      final config = FaProductConfig.fromJson(
        _valid()
          ..['tools'] = {
            'webSearch': {'url': 'https://api.aiin.by/v1/search/perplexity'},
            'webFetch': {'url': 'https://api.aiin.by/v1/web/fetch'},
          },
      );
      expect(config.agentName, 'Fa');
      expect(
        config.webTools?.webSearchUrl?.toString(),
        'https://api.aiin.by/v1/search/perplexity',
      );
      expect(
        config.webTools?.webFetchUrl?.toString(),
        'https://api.aiin.by/v1/web/fetch',
      );
    });

    test('absent tools section stays null; non-https urls are rejected', () {
      expect(FaProductConfig.fromJson(_valid()).webTools, isNull);
      expect(FaProductConfig.stock.webTools, isNull);
      for (final bad in ['http://api.aiin.by/v1', 'not a url', 42]) {
        expect(
          () => FaProductConfig.fromJson(
            _valid()
              ..['tools'] = {
                'webSearch': {'url': bad},
              },
          ),
          throwsFormatException,
          reason: 'url: $bad',
        );
      }
    });

    test('a credential nested under tools is still rejected', () {
      expect(
        () => FaProductConfig.fromJson(
          _valid()
            ..['tools'] = {
              'webSearch': {'url': 'https://api.aiin.by/v1', 'apiKey': 'sk'},
            },
        ),
        throwsFormatException,
      );
    });

    test('host endpoint maps do not become availability switches', () {
      // Product endpoint metadata and tool availability share the envelope
      // key but not semantics: the availability parser ignores the endpoint
      // map while FaProductConfig applies its own HTTPS/secret validation.
      final profile = _valid()
        ..['tools'] = {
          'webSearch': {'url': 'https://api.aiin.by/v1/search/perplexity'},
        };
      expect(FaProductConfig.fromJson(profile).productId, 'host-product');
      expect(ToolsConfig.fromJson(profile).isEmpty, isTrue);
    });
  });

  group('product header links (gh-2547)', () {
    test('parses valid links in declaration order, including duplicates', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'headerLinks': [
          {
            'label': ' Pricing ',
            'url': '  https://example.com/models?plan=pro  ',
            'icon': 'open_in_new',
          },
          {'label': 'Docs', 'url': 'http://localhost:8080/docs'},
          {'label': 'Docs', 'url': 'http://localhost:8080/docs'},
        ],
      });

      expect(config.headerLinks, hasLength(3));
      expect(config.headerLinks[0].label, 'Pricing');
      expect(
        config.headerLinks[0].url,
        Uri.parse('https://example.com/models?plan=pro'),
      );
      expect(config.headerLinks[0].icon, 'open_in_new');
      expect(config.headerLinks[1].icon, isNull);
      expect(config.headerLinks[2].url, config.headerLinks[1].url);
      expect(
        () => config.headerLinks.add(config.headerLinks[0]),
        throwsUnsupportedError,
      );
    });

    test(
      'missing, null, and empty declarations render the stock empty slot',
      () {
        expect(FaProductConfig.stock.headerLinks, isEmpty);
        expect(FaProductConfig.fromJson(_valid()).headerLinks, isEmpty);
        expect(
          FaProductConfig.fromJson({
            ..._valid(),
            'headerLinks': null,
          }).headerLinks,
          isEmpty,
        );
        expect(
          FaProductConfig.fromJson({
            ..._valid(),
            'headerLinks': <Object?>[],
          }).headerLinks,
          isEmpty,
        );
      },
    );

    test(
      'drops malformed and unsafe entries with a warning, keeping valid links',
      () {
        final warnings = <String>[];
        final config = FaProductConfig.fromJson({
          ..._valid(),
          'headerLinks': [
            {'label': 'Before', 'url': 'https://example.com/before'},
            {'label': 'JS', 'url': 'javascript:alert(1)'},
            {'label': 'Data', 'url': 'data:text/html,hello'},
            {'label': 'File', 'url': 'file:///etc/passwd'},
            {'label': 'Empty', 'url': '   '},
            {'label': 'Relative', 'url': '/docs'},
            {'label': 'Malformed', 'url': 'https://exa mple.com'},
            {'label': '', 'url': 'https://example.com/no-label'},
            {
              'label': 'Bad icon',
              'url': 'https://example.com/icon',
              'icon': 'code',
            },
            'not-an-entry',
            {'label': 'After', 'url': 'https://example.com/after'},
          ],
        }, onWarning: warnings.add);

        expect(config.headerLinks.map((link) => link.label), [
          'Before',
          'After',
        ]);
        expect(warnings, hasLength(9));
        expect(warnings.join('\n'), contains('headerLinks[1]'));
        expect(warnings.join('\n'), contains('headerLinks[9]'));
      },
    );

    test('a malformed headerLinks container is ignored with a warning', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'headerLinks': 'https://example.com',
      }, onWarning: warnings.add);
      expect(config.headerLinks, isEmpty);
      expect(warnings.single, contains('headerLinks'));
    });
  });

  group('product left rail (gh-2567)', () {
    test('stock has no rail and the chat logo click', () {
      expect(FaProductConfig.stock.rail, isNull);
      expect(FaProductConfig.stock.hasRail, isFalse);
      expect(FaProductConfig.stock.logoClick.isChat, isTrue);
    });

    test('absent rail and brand keep stock behavior without warnings', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson(
        _valid(),
        onWarning: warnings.add,
      );
      expect(config.rail, isNull);
      expect(config.hasRail, isFalse);
      expect(config.logoClick.isChat, isTrue);
      expect(warnings, isEmpty);
    });

    test('parses brand, link, and sessionFilters entries in order', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'brand': {
          'logoClick': {'url': 'https://host.example/home'},
        },
        'rail': [
          {'type': 'brand'},
          {
            'type': 'link',
            'label': ' Pricing ',
            'url': '  https://example.com/pricing  ',
            'icon': 'payments',
          },
          {
            'type': 'link',
            'label': 'Docs',
            'url': 'http://localhost:8080/docs',
          },
          {'type': 'sessionFilters'},
        ],
      });

      expect(config.hasRail, isTrue);
      final rail = config.rail!;
      expect(rail, hasLength(4));
      expect(rail[0], isA<FaProductRailBrand>());
      final link0 = rail[1] as FaProductRailLink;
      expect(link0.label, 'Pricing');
      expect(link0.url, Uri.parse('https://example.com/pricing'));
      expect(link0.icon, 'payments');
      final link1 = rail[2] as FaProductRailLink;
      expect(link1.label, 'Docs');
      expect(link1.icon, isNull);
      expect(rail[3], isA<FaProductRailSessionFilters>());
      expect(config.railHasBrand, isTrue);
      expect(config.railHasSessionFilters, isTrue);
      expect(config.railLinks.map((link) => link.label), ['Pricing', 'Docs']);
      expect(config.logoClick.url, Uri.parse('https://host.example/home'));
      expect(config.logoClick.isChat, isFalse);
      expect(
        () => config.rail!.add(const FaProductRailBrand()),
        throwsUnsupportedError,
      );
    });

    test('parses a balance entry and drops malformed ones', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'rail': [
          {
            'type': 'balance',
            'title': ' Баланс ',
            'icon': 'payments',
            'topUpUrl': ' https://www.aiin.by/app/ ',
          },
        ],
      });
      final balance = config.railBalance!;
      expect(balance.title, 'Баланс');
      expect(balance.icon, 'payments');
      expect(balance.topUpUrl, Uri.parse('https://www.aiin.by/app/'));
      expect(balance.appId, isNull);
      expect(FaProductConfig.stock.railBalance, isNull);

      final withApp = FaProductConfig.fromJson({
        ..._valid(),
        'rail': [
          {
            'type': 'balance',
            'topUpUrl': 'https://www.aiin.by/app/',
            'appId': 'balance',
          },
        ],
      });
      expect(withApp.railBalance!.appId, 'balance');

      final warnings = <String>[];
      final dropped = FaProductConfig.fromJson({
        ..._valid(),
        'rail': [
          {'type': 'balance'},
          {'type': 'balance', 'topUpUrl': 'not-a-url'},
          {
            'type': 'balance',
            'topUpUrl': 'https://example.com/buy',
            'icon': 'not_an_icon',
          },
          {'type': 'balance', 'topUpUrl': 'https://example.com/buy'},
        ],
      }, onWarning: warnings.add);
      expect(dropped.rail, hasLength(1));
      expect(
        dropped.railBalance!.topUpUrl,
        Uri.parse('https://example.com/buy'),
      );
      expect(dropped.railBalance!.title, isNull);
      expect(warnings.length, 3);
    });

    test(
      'rail links drop malformed entries with warnings, keeping the rest',
      () {
        final warnings = <String>[];
        final config = FaProductConfig.fromJson({
          ..._valid(),
          'rail': [
            {'type': 'link', 'label': 'Before', 'url': 'https://example.com/a'},
            {'type': 'link', 'label': 'JS', 'url': 'javascript:alert(1)'},
            {'type': 'link', 'label': '', 'url': 'https://example.com/b'},
            {'type': 'link', 'label': 'No url'},
            {
              'type': 'link',
              'label': 'Bad icon',
              'url': 'https://example.com/c',
              'icon': 'not_an_icon',
            },
            'not-an-entry',
            {'type': 'teleport'},
            {'label': 'No type', 'url': 'https://example.com/d'},
            {'type': 'link', 'label': 'After', 'url': 'https://example.com/e'},
            {'type': 'sessionFilters'},
          ],
        }, onWarning: warnings.add);

        final rail = config.rail!;
        expect(rail, hasLength(3));
        expect((rail[0] as FaProductRailLink).label, 'Before');
        expect((rail[1] as FaProductRailLink).label, 'After');
        expect(rail[2], isA<FaProductRailSessionFilters>());
        expect(warnings, hasLength(7));
        expect(warnings.join('\n'), contains('rail[5]'));
        expect(warnings.join('\n'), contains('rail[6]'));
      },
    );

    test('a malformed rail container is ignored with a warning', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'rail': 'not-a-list',
      }, onWarning: warnings.add);
      expect(config.rail, isNull);
      expect(warnings.single, contains('rail'));
    });

    test('logoClick variants parse to chat, url, and none', () {
      expect(
        FaProductConfig.fromJson({
          ..._valid(),
          'brand': {'logoClick': 'chat'},
        }).logoClick.isChat,
        isTrue,
      );
      final none = FaProductConfig.fromJson({
        ..._valid(),
        'brand': {'logoClick': 'none'},
      }).logoClick;
      expect(none.isChat, isFalse);
      expect(none.url, isNull);

      final url = FaProductConfig.fromJson({
        ..._valid(),
        'brand': {
          'logoClick': {'url': 'https://host.example/landing'},
        },
      }).logoClick;
      expect(url.url, Uri.parse('https://host.example/landing'));
    });

    test('an absent brand section defaults logoClick to chat', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'rail': [
          {'type': 'sessionFilters'},
        ],
      });
      expect(config.logoClick.isChat, isTrue);
    });

    test(
      'a malformed brand section or logoClick warns and falls back to chat',
      () {
        final warnings = <String>[];
        final config = FaProductConfig.fromJson({
          ..._valid(),
          'brand': 'nope',
          'rail': [
            {'type': 'brand'},
          ],
        }, onWarning: warnings.add);
        expect(config.logoClick.isChat, isTrue);

        final badValue = FaProductConfig.fromJson({
          ..._valid(),
          'brand': {'logoClick': 'teleport'},
        }, onWarning: warnings.add);
        expect(badValue.logoClick.isChat, isTrue);

        final badUrl = FaProductConfig.fromJson({
          ..._valid(),
          'brand': {
            'logoClick': {'url': 'javascript:alert(1)'},
          },
        }, onWarning: warnings.add);
        expect(badUrl.logoClick.isChat, isTrue);
        expect(warnings, hasLength(3));
        expect(warnings.join('\n'), contains('logoClick'));
      },
    );

    test('rail presence deprecates headerLinks: wide rail owns navigation, '
        'narrow keeps the links', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'headerLinks': [
          {'label': 'Pricing', 'url': 'https://example.com/p'},
        ],
        'rail': [
          {'type': 'link', 'label': 'Pricing', 'url': 'https://example.com/p'},
          {'type': 'sessionFilters'},
        ],
      }, onWarning: warnings.add);
      // The rail is a wide-only surface (ticket E3): parsing keeps the
      // declared links as the narrow-form-factor header fallback while
      // warning that the wide navigation moved into the rail.
      expect(config.headerLinks, hasLength(1));
      expect(config.railLinks, hasLength(1));
      expect(warnings.join('\n'), contains('headerLinks'));
      expect(warnings.join('\n'), contains('deprecated'));
      expect(warnings.join('\n'), contains('narrow'));
    });

    test('headerLinks without rail keep working with no deprecation', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'headerLinks': [
          {'label': 'Pricing', 'url': 'https://example.com/p'},
        ],
      }, onWarning: warnings.add);
      expect(config.headerLinks, hasLength(1));
      expect(warnings, isEmpty);
    });

    test('every declarative rail icon name is a stable snake_case id', () {
      for (final name in faProductRailIconNames) {
        expect(
          RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(name),
          isTrue,
          reason: 'icon name "$name" must be snake_case',
        );
      }
      expect(faProductRailIconNames, contains('open_in_new'));
      expect(faProductRailIconNames, contains('payments'));
      expect(faProductRailIconNames, isNot(contains('not_an_icon')));
    });
  });

  group('product rail app entries, flutterApps and panel mode (gh-2620)', () {
    test(
      'stock has no app rail entries, no flutterApps and auto panel mode',
      () {
        final config = FaProductConfig.fromJson({
          'productId': 'p',
          'displayName': 'Test',
        });
        expect(config.rail, isNull);
        expect(config.flutterApps, isEmpty);
        expect(config.panelMode, FaProductPanelMode.auto);
      },
    );

    test('an app rail entry parses id, dock and material icon', () {
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'rail': [
          {
            'type': 'app',
            'id': 'pricing',
            'title': 'Models & pricing',
            'dock': 'left',
            'icon': 'payments',
            'present': true,
          },
        ],
      });
      final app = config.rail!.single as FaProductRailApp;
      expect(app.appId, 'pricing');
      expect(app.title, 'Models & pricing');
      expect(app.dock, FaProductPanelDock.left);
      expect(app.icon, isA<FaProductMaterialIcon>());
      expect((app.icon as FaProductMaterialIcon).name, 'payments');
      expect(app.present, isTrue);
    });

    test('dock defaults to auto and may be omitted with the icon', () {
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'rail': [
          {'type': 'app', 'id': 'pricing'},
        ],
      });
      final app = config.rail!.single as FaProductRailApp;
      expect(app.dock, FaProductPanelDock.auto);
      expect(app.icon, isNull);
      expect(app.present, isFalse);
    });

    test('an svg rail icon carries the sanitized source', () {
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'rail': [
          {
            'type': 'app',
            'id': 'pricing',
            'icon': {
              'svg':
                  '<svg xmlns="http://www.w3.org/2000/svg" '
                  'viewBox="0 0 24 24"><path d="M1 1h4v4H1z"/></svg>',
            },
          },
        ],
      });
      final app = config.rail!.single as FaProductRailApp;
      final svg = app.icon! as FaProductSvgIconRef;
      expect(svg.source, contains('<path'));
    });

    test('a dangerous svg icon drops the entry with a warning', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'rail': [
          {
            'type': 'app',
            'id': 'pricing',
            'icon': {
              'svg':
                  '<svg viewBox="0 0 24 24">'
                  '<script>alert(1)</script></svg>',
            },
          },
          {'type': 'brand'},
        ],
      }, onWarning: warnings.add);
      expect(warnings, isNotEmpty);
      expect(config.rail!.single, isA<FaProductRailBrand>());
    });

    test('app entries drop malformed ids with warnings', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'rail': [
          {'type': 'app'},
          {'type': 'app', 'id': '   '},
          {'type': 'app', 'id': 'ok', 'dock': 'diagonal'},
          {'type': 'app', 'id': 'ok2', 'icon': 'not_a_material_name'},
        ],
      }, onWarning: warnings.add);
      // The invalid icon drops its whole entry (same rule as rail links).
      expect(config.rail, hasLength(1));
      expect(warnings, hasLength(4));
      expect(
        (config.rail![0] as FaProductRailApp).dock,
        FaProductPanelDock.auto,
      );
    });

    test('duplicate app ids keep the first entry and warn (E4)', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'rail': [
          {'type': 'app', 'id': 'pricing', 'dock': 'left'},
          {'type': 'app', 'id': 'pricing', 'dock': 'right'},
        ],
      }, onWarning: warnings.add);
      final apps = config.rail!.whereType<FaProductRailApp>().toList();
      expect(apps, hasLength(1));
      expect(apps.single.dock, FaProductPanelDock.left);
      expect(warnings.join(' '), contains('pricing'));
    });

    test('flutterApps parse ids, entries, docks and permissions', () {
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'flutterApps': [
          {
            'id': 'clock',
            'entry': 'clockPanelEntry',
            'title': 'Clock',
            'docks': ['left', 'right'],
            'permissions': ['storage'],
          },
          {'id': 'crm', 'entry': 'crmPanelEntry', 'title': 'CRM'},
        ],
      });
      expect(config.flutterApps, hasLength(2));
      final clock = config.flutterApps.first;
      expect(clock.id, 'clock');
      expect(clock.entry, 'clockPanelEntry');
      expect(clock.title, 'Clock');
      expect(clock.docks, [FaProductPanelDock.left, FaProductPanelDock.right]);
      expect(clock.permissions, ['storage']);
      final crm = config.flutterApps.last;
      expect(crm.docks, [FaProductPanelDock.left, FaProductPanelDock.right]);
      expect(crm.permissions, isEmpty);
    });

    test('flutterApps drop malformed entries with warnings', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'flutterApps': [
          {'id': '', 'entry': 'a', 'title': 'x'},
          {'id': 'b', 'entry': '', 'title': 'x'},
          {'id': 'c', 'entry': 'ok entry', 'title': 'x'},
          {'id': 'ok', 'entry': 'okEntry', 'title': 'y'},
          {'id': 'ok', 'entry': 'dupEntry', 'title': 'z'},
        ],
      }, onWarning: warnings.add);
      expect(config.flutterApps, hasLength(1));
      expect(config.flutterApps.single.entry, 'okEntry');
      expect(warnings, hasLength(4));
    });

    test('flutterApps icon accepts material names and svg', () {
      final config = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'flutterApps': [
          {
            'id': 'clock',
            'entry': 'clockPanelEntry',
            'title': 'Clock',
            'icon': 'work',
          },
          {
            'id': 'crm',
            'entry': 'crmPanelEntry',
            'title': 'CRM',
            'icon': {
              'svg':
                  '<svg xmlns="http://www.w3.org/2000/svg" '
                  'viewBox="0 0 24 24"><rect width="8" height="8"/></svg>',
            },
          },
        ],
      });
      expect(config.flutterApps[0].icon, isA<FaProductMaterialIcon>());
      expect(config.flutterApps[1].icon, isA<FaProductSvgIconRef>());
    });

    test('panels: single parses; unknown values fall back with a warning', () {
      final single = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'panels': 'single',
      });
      expect(single.panelMode, FaProductPanelMode.single);
      final warnings = <String>[];
      final fallback = FaProductConfig.fromJson({
        'productId': 'p',
        'displayName': 'Test',
        'panels': 'triple',
      }, onWarning: warnings.add);
      expect(fallback.panelMode, FaProductPanelMode.auto);
      expect(warnings, isNotEmpty);
    });

    test(
      'flutterApps stay absent from stock profiles and stock stays byte-stable',
      () {
        final warnings = <String>[];
        final config = FaProductConfig.fromJson({
          'productId': 'p',
          'displayName': 'Test',
        }, onWarning: warnings.add);
        expect(config.flutterApps, isEmpty);
        expect(warnings, isEmpty);
      },
    );
  });
  group('driveSync profile block (gh-2618)', () {
    test('parses mode/endpoint/budgets; lazy is the default mode', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'featureFlags': const ['cloudSync', 'driveSync'],
        'driveSync': _validDriveSync(
          mode: 'eager',
          cacheBudgetBytes: 1024,
          maxFileBytes: 2048,
        ),
      });
      expect(config.driveSyncConfig, isNotNull);
      expect(config.driveSyncConfig!.mode, DriveSyncMode.eager);
      expect(
        config.driveSyncConfig!.endpoint,
        Uri.parse('https://platform.example/v1'),
      );
      expect(config.driveSyncConfig!.cacheBudgetBytes, 1024);
      expect(config.driveSyncConfig!.maxFileBytes, 2048);
      expect(config.driveSyncEnabled, isTrue);

      final defaults = FaProductConfig.fromJson({
        ..._valid(),
        'featureFlags': const ['cloudSync', 'driveSync'],
        'driveSync': _validDriveSync(),
      });
      expect(
        defaults.driveSyncConfig!.mode,
        DriveSyncMode.lazy,
        reason: 'lazy is the profile default',
      );
      expect(
        defaults.driveSyncConfig!.cacheBudgetBytes,
        FaDriveSyncConfig.defaultCacheBudgetBytes,
      );
      expect(
        defaults.driveSyncConfig!.maxFileBytes,
        FaDriveSyncConfig.defaultMaxFileBytes,
      );
    });

    test('driveAutoResolve is a strict opt-in boolean', () {
      expect(FaProductConfig.stock.driveAutoResolve, isFalse);
      expect(FaProductConfig.fromJson(_valid()).driveAutoResolve, isFalse);
      expect(
        FaProductConfig.fromJson({
          ..._valid(),
          'driveAutoResolve': true,
        }).driveAutoResolve,
        isTrue,
      );
      expect(
        () =>
            FaProductConfig.fromJson({..._valid(), 'driveAutoResolve': 'true'}),
        throwsFormatException,
      );
    });

    test('flag-gated: config without the driveSync flag is not enabled', () {
      final config = FaProductConfig.fromJson({
        ..._valid(),
        'driveSync': _validDriveSync(),
      });
      expect(config.driveSyncConfig, isNotNull);
      expect(config.driveSyncEnabled, isFalse);
      expect(FaProductConfig.stock.driveSyncEnabled, isFalse);
    });

    test('I7: enabling driveSync suppresses the legacy Drive rail slot', () {
      final driveSyncProduct = FaProductConfig.fromJson({
        ..._valid(),
        'featureFlags': const ['cloudSync', 'drive', 'driveSync'],
        'drive': {'provider': 'jsr', 'extensionId': 'ext-1'},
        'driveSync': _validDriveSync(),
      });
      expect(
        driveSyncProduct.driveEnabled,
        isFalse,
        reason: 'products with driveSync MUST NOT render the Drive section',
      );

      final jsrOnlyProduct = FaProductConfig.fromJson({
        ..._valid(),
        'featureFlags': const ['cloudSync', 'drive'],
        'drive': {'provider': 'jsr', 'extensionId': 'ext-1'},
      });
      expect(
        jsrOnlyProduct.driveEnabled,
        isTrue,
        reason: 'legacy jsr browser products keep the slot',
      );
    });

    test('malformed blocks drop the feature with a warning, not a crash', () {
      String? warning;
      final dropped = FaProductConfig.fromJson({
        ..._valid(),
        'featureFlags': const ['cloudSync', 'driveSync'],
        'driveSync': _validDriveSync(endpoint: 'http://insecure.example/v1'),
      }, onWarning: (message) => warning = message);
      expect(
        dropped.driveSyncConfig,
        isNull,
        reason: 'non-HTTPS endpoint drops the block (exfiltration gate)',
      );
      expect(warning, isNotNull);

      final notAMap = FaProductConfig.fromJson({
        ..._valid(),
        'driveSync': 'lazy',
      }, onWarning: (message) => warning = message);
      expect(notAMap.driveSyncConfig, isNull);
      expect(warning, isNotNull);

      final noEndpoint = FaProductConfig.fromJson({
        ..._valid(),
        'featureFlags': const ['cloudSync', 'driveSync'],
        'driveSync': _validDriveSync(endpoint: null),
      }, onWarning: (message) => warning = message);
      expect(noEndpoint.driveSyncConfig, isNull);

      final badMode = FaProductConfig.fromJson({
        ..._valid(),
        'featureFlags': const ['cloudSync', 'driveSync'],
        'driveSync': _validDriveSync(mode: 'turbo'),
      });
      expect(badMode.driveSyncConfig, isNotNull);
      expect(
        badMode.driveSyncConfig!.mode,
        DriveSyncMode.lazy,
        reason: 'unknown mode falls back to the lazy default',
      );
    });
  });
}

/// The hostConnection section under test, with every field overridable.
Map<String, Object?> _hostConnection({
  Object? name = 'Host',
  Object? baseUrl = 'https://api.example/v1',
  Object? sessionBridge = const {
    'storage': 'localStorage',
    'key': 'host_agent_session',
  },
  Object? defaultModel = 'host/flash',
  Object? modelRoles = const {
    'default': 'host/flash',
    'slow': 'host/pro',
    'smol': 'host/flash',
  },
  Object? mediaSlots = const {
    'imageGeneration': {'model': 'host/image_gen'},
    'audioTts': {'model': 'host/tts'},
  },
  Object? quota = const {
    'status': 429,
    'errorCode': 'limit_reached',
    'url': 'https://app.example/',
  },
  Object? sessionAdopt,
  Object? apiKeyValue,
}) {
  final json = <String, Object?>{
    'name': ?name,
    'baseUrl': baseUrl,
    'sessionBridge': ?sessionBridge,
    'defaultModel': ?defaultModel,
    'modelRoles': ?modelRoles,
    'mediaSlots': ?mediaSlots,
    'quota': ?quota,
    'sessionAdopt': ?sessionAdopt,
  };
  // Placed at the TOP level of the section object (never a URL field) so
  // the recursive secret rejection is what fires.
  if (apiKeyValue != null) json['apiKeyValue'] = apiKeyValue;
  return json;
}

Map<String, Object?> _valid({
  String productId = 'host-product',
  String displayName = 'Host Workspace',
  Object? brandAssets = const {'icon192': 'icons/icon-192.png'},
  Object? driveEndpoint = 'https://drive.example/v1',
  Object? sessionEndpoint = 'https://sessions.example/v1',
  Object? apiEndpoint = 'https://api.example/v1',
  Object? authEndpoint = 'https://auth.example/authorize',
  Object? oauthCallback = 'https://app.example/oauth/callback',
  Object? legalLinks = const {'privacy': 'https://legal.example/privacy'},
  List<Object?> featureFlags = const ['cloudSync'],
  Object? apiKey,
  Object? extension,
  Object? hostConnection,
  Object? customTools,
  Object? providerKeys,
  Object? themeDirection,
  Object? providerCatalog,
  Object? signInUrl,
  Object? channels,
  Object? themePicker,
  Object? themePackIdOverride,
}) {
  final json = <String, Object?>{
    'productId': productId,
    'displayName': displayName,
    'description': 'A host-owned workspace',
    'brandAssets': brandAssets,
    'themePackId': 'host-theme',
    'authEndpoint': authEndpoint,
    'apiEndpoint': apiEndpoint,
    'driveEndpoint': driveEndpoint,
    'sessionEndpoint': sessionEndpoint,
    'oauthCallback': oauthCallback,
    'legalLinks': legalLinks,
    'featureFlags': featureFlags,
  };
  if (hostConnection != null) json['hostConnection'] = hostConnection;
  if (customTools != null) json['customTools'] = customTools;
  if (providerKeys != null) json['providerKeys'] = providerKeys;
  if (themeDirection != null) json['themeDirection'] = themeDirection;
  if (themePicker != null) json['themePicker'] = themePicker;
  if (providerCatalog != null) json['providerCatalog'] = providerCatalog;
  if (signInUrl != null) json['signInUrl'] = signInUrl;
  if (channels != null) json['channels'] = channels;
  if (themePicker != null) json['themePicker'] = themePicker;
  if (apiKey case final key?) json['apiKey'] = key;
  if (extension case final value?) json['extension'] = value;
  return json;
}

Map<String, Object?> _validDriveSync({
  Object? mode,
  Object? endpoint = 'https://platform.example/v1',
  Object? cacheBudgetBytes,
  Object? maxFileBytes,
}) => {
  'mode': ?mode,
  'endpoint': ?endpoint,
  'cacheBudgetBytes': ?cacheBudgetBytes,
  'maxFileBytes': ?maxFileBytes,
};
