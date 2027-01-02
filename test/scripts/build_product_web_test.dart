// The first build compiles the real Drive worker with dart2js -O2.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/js_ext/trust.dart';
import 'package:test/test.dart';

import '../../scripts/build_product_web.dart';

void main() {
  late Directory workerCache;

  late Directory temp;
  late Directory assets;
  late File profile;

  setUpAll(() {
    workerCache = Directory.systemTemp.createTempSync('fa-drive-worker-cache-');
  });

  tearDownAll(() {
    workerCache.deleteSync(recursive: true);
  });

  Future<void>? compiledWorker;

  // The worker is identical for every product profile. Compile the real
  // worker once per test file and copy it into each build, otherwise the
  // dart2js -O2 compilation runs dozens of times and exceeds CI budgets.
  Future<void> cachedWorker(String outputPath) async {
    compiledWorker ??= compileDriveWorker(workerCache.path);
    await compiledWorker;
    File(
      '${workerCache.path}/fah_drive_worker.js',
    ).copySync('$outputPath/fah_drive_worker.js');
  }

  Future<void> buildCachedProductWeb({
    String? profilePath,
    String? assetsPath,
    String outputPath = 'flutter_app/build/web',
    String? baseHref,
    bool validateOnly = false,
    FlutterWebBuild? builder,
    FinalRename? finalRename,
    List<String> extDirs = const [],
  }) => buildProductWeb(
    profilePath: profilePath,
    assetsPath: assetsPath,
    outputPath: outputPath,
    baseHref: baseHref,
    validateOnly: validateOnly,
    builder: builder,
    finalRename: finalRename,
    extDirs: extDirs,
    workerCompile: cachedWorker,
  );

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('fa-product-web-test-');
    assets = Directory('${temp.path}/assets')..createSync();
    profile = File('${temp.path}/product.json');
    _writeAssets(assets);
    profile.writeAsStringSync(jsonEncode(_profile()));
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  Future<String> buildFromRealIndex(String output, {String? baseHref}) async {
    final realIndex = File('flutter_app/web/index.html').readAsStringSync();
    await buildCachedProductWeb(
      profilePath: profile.path,
      assetsPath: assets.path,
      outputPath: output,
      baseHref: baseHref,
      builder: (path) async {
        final shell = _fixtureShell(Directory(path));
        File('${shell.path}/index.html').writeAsStringSync(realIndex);
      },
    );
    return File('$output/index.html').readAsStringSync();
  }

  test(
    'stock invocation is byte-compatible and creates no product globals',
    () async {
      final output = '${temp.path}/stock-web';
      await buildCachedProductWeb(
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final worker = File('$output/fah_drive_worker.js').readAsStringSync();
      expect(worker, contains("importScripts('product_config.js'"));
      expect(worker, contains('__fahDriveLoad'));
      expect(File('$output/product_config.js').existsSync(), isFalse);
      expect(File('$output/product_config.json').existsSync(), isFalse);
      expect(
        File('$output/flutter_service_worker.js').readAsStringSync(),
        contains("cacheName = 'flutter-app'"),
      );
      expect(
        File('$output/index.html').readAsStringSync(),
        contains('<title>Fa</title>'),
      );
    },
  );

  test(
    'stock --assets without a profile is rejected before building',
    () async {
      var called = false;
      await expectLater(
        buildCachedProductWeb(
          assetsPath: assets.path,
          builder: (path) async => called = true,
        ),
        throwsFormatException,
      );
      expect(called, isFalse);
    },
  );

  test(
    'stock --base-href without a profile is rejected before building',
    () async {
      var called = false;
      await expectLater(
        buildCachedProductWeb(
          outputPath: '${temp.path}/stock-base-href',
          baseHref: '/agent/',
          builder: (path) async => called = true,
        ),
        throwsFormatException,
      );
      expect(called, isFalse);
    },
  );

  test(
    'branded build validates and atomically stages the complete static shell',
    () async {
      final output = '${temp.path}/branded-web';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final html = File('$output/index.html').readAsStringSync();
      expect(html, contains('<title>Host &amp; Workspace</title>'));
      expect(html, contains('content="Host &amp; Workspace"'));
      expect(html, contains('src="splash.png"'));
      expect(
        html.indexOf('product_config.js'),
        lessThan(html.indexOf('fs_store.js')),
      );
      final manifest =
          jsonDecode(File('$output/manifest.json').readAsStringSync())
              as Map<String, Object?>;
      expect(manifest['name'], 'Host & Workspace');
      expect(manifest['short_name'], 'Host & Workspace');
      final productJs = File('$output/product_config.js').readAsStringSync();
      expect(productJs, contains('window.__faProductStorageNamespace'));
      expect(productJs, contains('fa-product:host-product:schema:1'));
      expect(
        File('$output/flutter_service_worker.js').readAsStringSync(),
        contains('fa-product:host-product:schema:1:web-app'),
      );
      expect(
        File('$output/flutter_service_worker.js').readAsStringSync(),
        contains('key.startsWith("fa-product:host-product:")'),
      );
      for (final path in [
        'icons/Icon-192.png',
        'icons/Icon-512.png',
        'icons/Icon-maskable-192.png',
        'icons/Icon-maskable-512.png',
        'favicon.png',
        'splash.png',
        'product_config.json',
      ]) {
        expect(File('$output/$path').existsSync(), isTrue, reason: path);
      }
    },
  );

  test('staged profile publishes only safe runtime brand asset URLs', () async {
    final output = '${temp.path}/runtime-brand-assets';
    await buildFromRealIndex(output);
    final script = File('$output/product_config.js').readAsStringSync();
    final encoded = RegExp(
      r'window.__faProductProfile = (.*);',
    ).firstMatch(script)!.group(1)!;
    final runtime = FaProductConfig.fromJson(
      (jsonDecode(encoded) as Map).cast<String, Object?>(),
    );

    expect(runtime.brandAssets['icon192'], 'icons/Icon-192.png');
    expect(runtime.brandAssets['icon512'], 'icons/Icon-512.png');
    expect(runtime.brandAssets['favicon'], 'favicon.png');
    expect(runtime.brandAssets['splash'], 'splash.png');
    expect(runtime.defaultProviderKey, 'aiin');
    expect(runtime.localeStorageKey, 'host_lang');
    for (final path in runtime.brandAssets.values) {
      expect(File('$output/$path').existsSync(), isTrue, reason: path);
    }
    expect(File('$output/icon-192.png').existsSync(), isFalse);
  });

  test('real stock index leaves exactly one visible branded splash', () async {
    final output = '${temp.path}/real-index-splash';
    final html = await buildFromRealIndex(output);
    final splashElements = RegExp(
      r'<(?:img|div)\b[^>]*\bid="(?:fah-splash|fa-product-splash)"[^>]*>',
    ).allMatches(html).toList();

    expect(splashElements, hasLength(1));
    expect(splashElements.single.group(0), contains('id="fa-product-splash"'));
    expect(splashElements.single.group(0), contains('src="splash.png"'));
    expect(html, isNot(contains('Loading flutter_agent_harness')));
    expect(html, isNot(contains('<div class="fah-name">Fa</div>')));
  });

  test('real stock index uses the branded asset as its primary icon', () async {
    final output = '${temp.path}/real-index-icon';
    final html = await buildFromRealIndex(output);
    final primaryIcon = RegExp(
      r'<link\b(?=[^>]*\brel="icon")[^>]*>',
    ).firstMatch(html);

    expect(primaryIcon, isNotNull);
    expect(primaryIcon!.group(0), contains('type="image/png"'));
    expect(primaryIcon.group(0), contains('href="favicon.png"'));
    expect(primaryIcon.group(0), isNot(contains('favicon.svg')));
  });

  test('branded build applies a validated subpath base href', () async {
    final output = '${temp.path}/real-index-base-href';
    final html = await buildFromRealIndex(output, baseHref: '/agent/');

    expect(html, contains('<base href="/agent/">'));
    expect(html, isNot(contains(r'$FLUTTER_BASE_HREF')));
  });

  test('invalid base href fails before Flutter or an output app', () async {
    var called = false;
    final output = '${temp.path}/invalid-base-href';
    await expectLater(
      buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        baseHref: 'https://evil.example/',
        builder: (path) async => called = true,
      ),
      throwsFormatException,
    );
    expect(called, isFalse);
    expect(Directory(output).existsSync(), isFalse);
  });

  test('validate-only performs no build and writes no app', () async {
    final output = '${temp.path}/not-created';
    var called = false;
    await buildCachedProductWeb(
      profilePath: profile.path,
      assetsPath: assets.path,
      outputPath: output,
      validateOnly: true,
      builder: (path) async => called = true,
    );
    expect(called, isFalse);
    expect(Directory(output).existsSync(), isFalse);
  });

  test('wrong icon dimensions fail BEFORE Flutter or an output app', () async {
    File('${assets.path}/icon-192.png').writeAsBytesSync(_png(191));
    var called = false;
    final output = '${temp.path}/bad-web';
    await expectLater(
      buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async {
          called = true;
          _fixtureShell(Directory(path));
        },
      ),
      throwsFormatException,
    );
    expect(called, isFalse);
    expect(Directory(output).existsSync(), isFalse);
  });

  test('missing required splash fails before build', () async {
    File('${assets.path}/splash.png').deleteSync();
    var called = false;
    await expectLater(
      buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        builder: (path) async => called = true,
      ),
      throwsFormatException,
    );
    expect(called, isFalse);
  });

  test('credential-shaped profile fields never reach a build', () async {
    final json = _profile()..['oauthClientSecret'] = 'do-not-emit';
    profile.writeAsStringSync(jsonEncode(json));
    var called = false;
    await expectLater(
      buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        builder: (path) async => called = true,
      ),
      throwsFormatException,
    );
    expect(called, isFalse);
  });

  group('hostConnection emission (issue #2391)', () {
    test('validate-only accepts a valid hostConnection profile', () async {
      profile.writeAsStringSync(jsonEncode(_profile(hostConnection: true)));
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: '${temp.path}/not-built',
        validateOnly: true,
        builder: (path) async => throw StateError('must not build'),
      );
    });

    test(
      'validate-only rejects the malformed variants before Flutter',
      () async {
        Object? mutateA(Object? section) =>
            (section! as Map<String, Object?>)
              ..['baseUrl'] = 'https://other.example/v1';
        Object? mutateB(Object? section) =>
            (section! as Map<String, Object?>)..remove('defaultModel');
        Object? mutateC(Object? section) =>
            (section! as Map<String, Object?>)['sessionBridge'] = {
              'storage': 'cookie',
              'key': 'k',
            };
        Object? mutateD(Object? section) =>
            (section! as Map<String, Object?>)['modelRoles'] = {
              'nonsense': 'host/x',
            };
        Object? mutateE(Object? section) =>
            (section! as Map<String, Object?>)['apiKey'] = 'sk-hunt';
        for (final mutation in [mutateA, mutateB, mutateC, mutateD, mutateE]) {
          final json = _profile(hostConnection: true, mutate: mutation);
          profile.writeAsStringSync(jsonEncode(json));
          var called = false;
          await expectLater(
            buildCachedProductWeb(
              profilePath: profile.path,
              assetsPath: assets.path,
              outputPath: '${temp.path}/not-built',
              validateOnly: true,
              builder: (path) async => called = true,
            ),
            throwsFormatException,
            reason: 'variant produced by $mutation',
          );
          expect(called, isFalse);
        }
      },
    );

    test(
      'validate-only rejects hostConnection together with cloudSync',
      () async {
        final json = _profile()
          ..['hostConnection'] = {
            'baseUrl': 'https://api.example/v1',
            'sessionBridge': {'storage': 'localStorage', 'key': 'k'},
            'defaultModel': 'host/flash',
          };
        profile.writeAsStringSync(jsonEncode(json));
        await expectLater(
          buildCachedProductWeb(
            profilePath: profile.path,
            assetsPath: assets.path,
            outputPath: '${temp.path}/not-built',
            validateOnly: true,
            builder: (path) async {},
          ),
          throwsFormatException,
        );
      },
    );

    test(
      'emitted product_config carries the section verbatim, no secrets',
      () async {
        profile.writeAsStringSync(jsonEncode(_profile(hostConnection: true)));
        final output = '${temp.path}/branded-host';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final emitted =
            jsonDecode(File('$output/product_config.json').readAsStringSync())
                as Map<String, Object?>;
        expect(emitted['hostConnection'], {
          'name': 'Host',
          'baseUrl': 'https://api.example/v1',
          'sessionBridge': {
            'storage': 'localStorage',
            'key': 'host_agent_session',
          },
          'defaultModel': 'host/flash',
          'modelRoles': {'default': 'host/flash', 'smol': 'host/flash'},
          'mediaSlots': {
            'imageGeneration': {'model': 'host/image_gen'},
          },
          'quota': {'status': 429, 'errorCode': 'limit_reached'},
        });
        expect(emitted['customTools'], [
          {
            'name': 'aiin_tools',
            'description': 'AIN account and model API',
            'module': 'assets/custom_tools/aiin_tools.js',
            'approvalTier': 'exec',
            'parameters': {'type': 'object'},
          },
        ]);
        final js = File('$output/product_config.js').readAsStringSync();
        expect(js, contains('"sessionBridge"'));
        expect(js, contains('"customTools"'));
        expect(js.contains('sk-'), isFalse);
      },
    );

    test('audioTts voice has emitted JSON/JS parity', () async {
      final json = _profile(
        hostConnection: true,
        mutate: (section) => (section! as Map<String, Object?>)
          ..['mediaSlots'] = {
            'audioTts': {
              'model': 'deepgram/flux-tts',
              'voice': 'flux-andrei-ru',
            },
          },
      );
      profile.writeAsStringSync(jsonEncode(json));
      final output = '${temp.path}/audio-tts-voice';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final emitted = File('$output/product_config.json').readAsStringSync();
      final slot =
          ((jsonDecode(emitted) as Map<String, Object?>)['hostConnection']
                  as Map<String, Object?>)['mediaSlots']
              as Map<String, Object?>;
      expect(slot, {
        'audioTts': {'model': 'deepgram/flux-tts', 'voice': 'flux-andrei-ru'},
      });
      final js = File('$output/product_config.js').readAsStringSync();
      expect(js, contains('"voice":"flux-andrei-ru"'));
    });

    test(
      'transcription chatCompletionsAudio has emitted JSON/JS parity',
      () async {
        final json = _profile(
          hostConnection: true,
          mutate: (section) =>
              (section! as Map<String, Object?>)
                ..['mediaSlots'] = {
                  'transcription': {
                    'model': 'aiin/aiin_transcribe',
                    'wire': 'chatCompletionsAudio',
                  },
                },
        );
        profile.writeAsStringSync(jsonEncode(json));
        final output = '${temp.path}/transcription-wire';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final emitted = File('$output/product_config.json').readAsStringSync();
        final slot =
            ((jsonDecode(emitted) as Map<String, Object?>)['hostConnection']
                    as Map<String, Object?>)['mediaSlots']
                as Map<String, Object?>;
        expect(slot, {
          'transcription': {
            'model': 'aiin/aiin_transcribe',
            'wire': 'chatCompletionsAudio',
          },
        });
        final js = File('$output/product_config.js').readAsStringSync();
        expect(js, contains('"wire":"chatCompletionsAudio"'));
        expect(js, contains('"model":"aiin/aiin_transcribe"'));
      },
    );

    test('providerCatalog + signInUrl ride the emitted profile', () async {
      final json = _profile(hostConnection: true)
        ..['providerCatalog'] = 'host-only'
        ..['signInUrl'] = 'https://app.example/app/';
      profile.writeAsStringSync(jsonEncode(json));
      final output = '${temp.path}/branded-hostonly';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final emitted =
          jsonDecode(File('$output/product_config.json').readAsStringSync())
              as Map<String, Object?>;
      expect(emitted['providerCatalog'], 'host-only');
      expect(emitted['signInUrl'], 'https://app.example/app/');
    });

    test(
      'channels + visual policy ride the emitted profile (addendum 5)',
      () async {
        final json = _profile(hostConnection: true)
          ..['channels'] = 'host-only'
          ..['themePicker'] = 'profile-locked'
          ..['wallpaperEnabled'] = false
          ..['themePack'] = {
            'name': 'AIIN Porcelain',
            'version': '1.0.0',
            'colors': {
              'dark': {
                'background': '#07080D',
                'surface': '#101218',
                'text': '#E9EAEE',
                'accent': '#4ADE80',
                'accent2': '#A78BFA',
                'onAccent': '#07080D',
              },
              'light': {
                'background': '#F4F2EE',
                'surface': '#FAF8F5',
                'text': '#1C1B18',
                'accent': '#4ADE80',
                'accent2': '#A78BFA',
                'onAccent': '#07080D',
              },
            },
          }
          ..['themePackId'] = 'aiin-porcelain';
        profile.writeAsStringSync(jsonEncode(json));
        final output = '${temp.path}/branded-add5';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final emitted =
            jsonDecode(File('$output/product_config.json').readAsStringSync())
                as Map<String, Object?>;
        expect(emitted['channels'], 'host-only');
        expect(emitted['themePicker'], 'profile-locked');
        expect(emitted['wallpaperEnabled'], isFalse);
        // Stock: no fields → no keys (REG).
        final plain = _profile();
        profile.writeAsStringSync(jsonEncode(plain));
        final plainOut = '${temp.path}/branded-plain-add5';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: plainOut,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final plainEmitted =
            jsonDecode(File('$plainOut/product_config.json').readAsStringSync())
                as Map<String, Object?>;
        expect(plainEmitted.containsKey('channels'), isFalse);
        expect(plainEmitted.containsKey('themePicker'), isFalse);
        expect(plainEmitted.containsKey('wallpaperEnabled'), isFalse);
      },
    );

    test(
      'agentName + tools ride the emitted profile (gh-2391 addendum 9)',
      () async {
        final json = _profile(hostConnection: true)
          ..['agentName'] = 'AIN Agent'
          ..['tools'] = {
            'webSearch': {'url': 'https://api.ain.by/v1/search/perplexity'},
            'webFetch': {'url': 'https://api.ain.by/v1/web/fetch'},
          };
        profile.writeAsStringSync(jsonEncode(json));
        final output = '${temp.path}/branded-add9';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final emitted =
            jsonDecode(File('$output/product_config.json').readAsStringSync())
                as Map<String, Object?>;
        expect(emitted['agentName'], 'AIN Agent');
        expect(emitted['tools'], {
          'webSearch': {'url': 'https://api.ain.by/v1/search/perplexity'},
          'webFetch': {'url': 'https://api.ain.by/v1/web/fetch'},
        });
        // The web runtime parses THIS file: the recursive secret rejection
        // must pass on the way back, and both fields survive the round-trip.
        final runtime = FaProductConfig.fromJson(emitted);
        expect(runtime.agentName, 'AIN Agent');
        expect(
          runtime.webTools?.webSearchUrl?.toString(),
          'https://api.ain.by/v1/search/perplexity',
        );
        expect(
          runtime.webTools?.webFetchUrl?.toString(),
          'https://api.ain.by/v1/web/fetch',
        );

        // Stock: no fields → no keys (REG).
        final plain = _profile();
        profile.writeAsStringSync(jsonEncode(plain));
        final plainOut = '${temp.path}/branded-plain-add9';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: plainOut,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final plainEmitted =
            jsonDecode(File('$plainOut/product_config.json').readAsStringSync())
                as Map<String, Object?>;
        expect(plainEmitted.containsKey('agentName'), isFalse);
        expect(plainEmitted.containsKey('tools'), isFalse);
      },
    );

    test('profile without the section emits no hostConnection key', () async {
      final output = '${temp.path}/branded-plain';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final emitted =
          jsonDecode(File('$output/product_config.json').readAsStringSync())
              as Map<String, Object?>;
      expect(emitted.containsKey('hostConnection'), isFalse);
    });
  });
  test(
    'a failed Flutter build preserves the previously published shell',
    () async {
      final output = Directory('${temp.path}/existing-web')..createSync();
      File('${output.path}/sentinel.txt').writeAsStringSync('known-good');
      await expectLater(
        buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output.path,
          builder: (path) async => throw const ProcessException('flutter', []),
        ),
        throwsA(isA<ProcessException>()),
      );
      expect(
        File('${output.path}/sentinel.txt').readAsStringSync(),
        'known-good',
      );
      expect(File('${output.path}/product_config.js').existsSync(), isFalse);
    },
  );

  test(
    'an injected final-rename failure restores the last good build',
    () async {
      final output = Directory('${temp.path}/existing-web')..createSync();
      File('${output.path}/sentinel.txt').writeAsStringSync('known-good');
      Directory? staging;

      await expectLater(
        buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output.path,
          builder: (path) async {
            staging = Directory(path);
            _fixtureShell(Directory(path));
          },
          finalRename: (directory, outputPath) {
            throw FileSystemException('injected final rename', outputPath);
          },
        ),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.message,
            'message',
            'injected final rename',
          ),
        ),
      );

      expect(
        File('${output.path}/sentinel.txt').readAsStringSync(),
        'known-good',
      );
      expect(File('${output.path}/product_config.js').existsSync(), isFalse);
      expect(staging, isNotNull);
      expect(staging!.existsSync(), isFalse);
      expect(
        output.parent.listSync().where(
          (entry) => entry.path.startsWith('${output.path}.backup-'),
        ),
        isEmpty,
      );
    },
  );

  test(
    'an unrecognized cache seam fails instead of shipping shared caches',
    () async {
      final output = '${temp.path}/bad-cache';
      await expectLater(
        buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async {
            final dir = _fixtureShell(Directory(path));
            File(
              '${dir.path}/flutter_service_worker.js',
            ).writeAsStringSync('const renamedCache = "unrecognized";');
          },
        ),
        throwsFormatException,
      );
      expect(Directory(output).existsSync(), isFalse);
    },
  );

  test(
    'validate-only build warns on stderr for rejected headerLinks',
    () async {
      final json = _profile()
        ..['headerLinks'] = [
          {'label': 'Unsafe', 'url': 'javascript:alert(1)'},
        ];
      profile.writeAsStringSync(jsonEncode(json));

      final result = await Process.run(Platform.resolvedExecutable, [
        'run',
        'scripts/build_product_web.dart',
        '--profile',
        profile.path,
        '--assets',
        assets.path,
        '--validate-only',
      ]);

      expect(result.exitCode, 0, reason: result.stderr as String);
      expect(result.stdout, contains('valid product profile: host-product'));
      expect(
        result.stderr,
        contains('warning: product headerLinks[0] dropped:'),
      );
    },
  );

  test(
    'IT-1: staged runtime emits safe headerLinks in declaration order',
    () async {
      final json = _profile()
        ..['headerLinks'] = [
          {
            'label': 'Pricing',
            'url': ' https://www.example.com/models ',
            'icon': 'open_in_new',
          },
          {'label': 'Unsafe', 'url': 'javascript:alert(1)'},
          {'label': 'Docs', 'url': 'http://localhost:8080/docs'},
        ];
      profile.writeAsStringSync(jsonEncode(json));
      final output = '${temp.path}/header-links-web';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );

      final script = File('$output/product_config.js').readAsStringSync();
      expect(script, isNot(contains('javascript:')));
      final encoded = RegExp(
        r'window.__faProductProfile = (.*);',
      ).firstMatch(script)!.group(1)!;
      final runtime = jsonDecode(encoded) as Map<String, Object?>;
      expect(runtime['headerLinks'], [
        {
          'label': 'Pricing',
          'url': 'https://www.example.com/models',
          'icon': 'open_in_new',
        },
        {'label': 'Docs', 'url': 'http://localhost:8080/docs', 'icon': null},
      ]);
      final stagedProfileText = File(
        '$output/product_config.json',
      ).readAsStringSync();
      expect(stagedProfileText, isNot(contains('javascript:')));
      final staged = jsonDecode(stagedProfileText) as Map<String, Object?>;
      expect(staged['headerLinks'], runtime['headerLinks']);

      final runtimeConfig = FaProductConfig.fromJson(runtime);
      expect(runtimeConfig.headerLinks.map((link) => link.label), [
        'Pricing',
        'Docs',
      ]);
    },
  );

  test('gh-2567: staged runtime emits the rail in declaration order and '
      'brand.logoClick', () async {
    final json = _profile()
      ..['rail'] = [
        {'type': 'brand'},
        {
          'type': 'link',
          'label': 'Pricing',
          'url': ' https://www.example.com/models ',
          'icon': 'open_in_new',
        },
        {'type': 'link', 'label': 'Unsafe', 'url': 'javascript:alert(1)'},
        {'type': 'link', 'label': 'Docs', 'url': 'https://example.com/docs'},
        {'type': 'bogus'},
        {'type': 'sessionFilters'},
      ]
      ..['brand'] = {
        'logoClick': {'url': 'https://www.example.com/home'},
      };
    profile.writeAsStringSync(jsonEncode(json));
    final output = '${temp.path}/rail-web';
    await buildCachedProductWeb(
      profilePath: profile.path,
      assetsPath: assets.path,
      outputPath: output,
      builder: (path) async => _fixtureShell(Directory(path)),
    );

    final runtime = _emittedRuntimeProfile(output);
    expect(runtime['rail'], [
      {'type': 'brand'},
      {
        'type': 'link',
        'label': 'Pricing',
        'url': 'https://www.example.com/models',
        'icon': 'open_in_new',
      },
      {
        'type': 'link',
        'label': 'Docs',
        'url': 'https://example.com/docs',
        'icon': null,
      },
      {'type': 'sessionFilters'},
    ]);
    expect(runtime['brand'], {
      'logoClick': {'url': 'https://www.example.com/home'},
    });
    final staged =
        jsonDecode(File('$output/product_config.json').readAsStringSync())
            as Map<String, Object?>;
    expect(staged['rail'], runtime['rail']);
    expect(staged['brand'], runtime['brand']);

    final runtimeConfig = FaProductConfig.fromJson(runtime);
    expect(runtimeConfig.hasRail, isTrue);
    expect(runtimeConfig.railHasBrand, isTrue);
    expect(runtimeConfig.railHasSessionFilters, isTrue);
    expect(runtimeConfig.railLinks.map((link) => link.label), [
      'Pricing',
      'Docs',
    ]);
    expect(runtimeConfig.railLinks.first.icon, 'open_in_new');
    expect(runtimeConfig.logoClick.kind, FaProductLogoClickKind.url);
    expect(
      runtimeConfig.logoClick.url.toString(),
      'https://www.example.com/home',
    );
  });

  test('gh-2567: brand.logoClick "none" rides the emitted profile', () async {
    final json = _profile()..['brand'] = {'logoClick': 'none'};
    profile.writeAsStringSync(jsonEncode(json));
    final output = '${temp.path}/logo-none-web';
    await buildCachedProductWeb(
      profilePath: profile.path,
      assetsPath: assets.path,
      outputPath: output,
      builder: (path) async => _fixtureShell(Directory(path)),
    );

    final runtime = _emittedRuntimeProfile(output);
    expect(runtime['brand'], {'logoClick': 'none'});
    expect(
      FaProductConfig.fromJson(runtime).logoClick.kind,
      FaProductLogoClickKind.none,
    );
  });

  test(
    'gh-2567: stock defaults stay absent from the emitted profile',
    () async {
      // No rail and the stock `chat` logo click: no new keys, so stock
      // profiles stay byte-stable.
      final stockOutput = '${temp.path}/stock-web';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: stockOutput,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final stock = _emittedRuntimeProfile(stockOutput);
      expect(stock.containsKey('rail'), isFalse);
      expect(stock.containsKey('brand'), isFalse);

      // An explicit stock `chat` logo click parses as the default and is not
      // re-emitted; a declared EMPTY rail is (a product-only rail).
      final json = _profile()
        ..['rail'] = <Object?>[]
        ..['brand'] = {'logoClick': 'chat'};
      profile.writeAsStringSync(jsonEncode(json));
      final explicitOutput = '${temp.path}/explicit-stock-web';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: explicitOutput,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final explicit = _emittedRuntimeProfile(explicitOutput);
      expect(explicit['rail'], isEmpty);
      expect(explicit.containsKey('brand'), isFalse);
      final runtimeConfig = FaProductConfig.fromJson(explicit);
      expect(runtimeConfig.hasRail, isTrue);
      expect(runtimeConfig.logoClick.kind, FaProductLogoClickKind.chat);
    },
  );

  group('gh-258: the drive block rides the emitted profile', () {
    // The AC1 AIN-shaped block: exactly the three public fields of the
    // gh-2573 v4 contract — the harness never learns a drive endpoint.
    const validDrive = {
      'provider': 'jsr',
      'extensionId': 'ain.drive',
      'cacheBudgetBytes': 209715200,
    };
    // E9: one shared malformed fixture drives BOTH sides of the contract —
    // the strict branded build refuses it (AC4) while a runtime tamper
    // drops it with a warning and boot proceeds (AC7).
    const malformedDrive = {
      'provider': 'webdav',
      'extensionId': 'ain.drive',
      'cacheBudgetBytes': 209715200,
    };

    Map<String, Object?> driveProfile({Object? drive, List<String>? flags}) =>
        _profile()
          ..['featureFlags'] = flags ?? ['drive']
          ..['drive'] = drive ?? validDrive;

    test('AC1: a drive-ful profile emits the block with exactly its '
        'three public fields and enables the slot at runtime', () async {
      profile.writeAsStringSync(jsonEncode(driveProfile()));
      final output = '${temp.path}/drive-web';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final runtime = _emittedRuntimeProfile(output);
      // Map equality pins the exact three-field shape: no endpoint, no
      // extra key can ride the block.
      expect(runtime['drive'], {
        'provider': 'jsr',
        'extensionId': 'ain.drive',
        'cacheBudgetBytes': 209715200,
      });
      final staged =
          jsonDecode(File('$output/product_config.json').readAsStringSync())
              as Map<String, Object?>;
      expect(staged['drive'], runtime['drive']);
      // E2E-1 at VM level: the staged profile script parses through the
      // same decoder tail the web shell uses (FaProductConfig.fromJson)
      // and flips the drive slot on — desktop parity.
      final webConfig = FaProductConfig.fromJson(runtime);
      expect(webConfig.driveConfig?.extensionId, 'ain.drive');
      expect(webConfig.driveEnabled, isTrue);
    });

    test(
      'AC3/E6: drive-less and alias-only profiles emit no drive key',
      () async {
        final output = '${temp.path}/drive-less-web';
        await buildCachedProductWeb(
          profilePath:
              profile.path, // _profile() carries driveAliases, no drive
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final runtime = _emittedRuntimeProfile(output);
        expect(runtime.containsKey('drive'), isFalse);
        expect(runtime['driveAliases'], isEmpty);
        expect(FaProductConfig.fromJson(runtime).driveEnabled, isFalse);
      },
    );

    test('AC3: the drive-less branded profile script stays byte-identical '
        'to the pre-gh-258 snapshot', () async {
      final output = '${temp.path}/drive-less-snapshot';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      expect(
        File('$output/product_config.js').readAsStringSync(),
        _preGh258ProductConfigJs,
      );
    });

    test('AC2/E1/E2/E4: the emitted profile is semantically identical to '
        'the desktop parse over the fixture corpus', () async {
      final corpus = <String, Map<String, Object?>>{
        'drive + flag': driveProfile(),
        'drive without flag (E1)': driveProfile(flags: <String>[]),
        'flag without drive (E2)': _profile()..['featureFlags'] = ['drive'],
        'default budget': driveProfile(
          drive: {'provider': 'jsr', 'extensionId': 'ain.drive'},
        ),
        // E4: the parser declares no ceiling — the build must not invent
        // one; a large positive int pins the parser's answer.
        'large positive budget (E4)': driveProfile(
          drive: {
            'provider': 'jsr',
            'extensionId': 'ain.drive',
            'cacheBudgetBytes': 10 * 1024 * 1024 * 1024,
          },
        ),
      };
      var name = '';
      for (final entry in corpus.entries) {
        name = entry.key;
        profile.writeAsStringSync(jsonEncode(entry.value));
        final output =
            '${temp.path}/parity-${corpus.keys.toList().indexOf(name)}';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final desktop = FaProductConfig.fromJson(entry.value);
        final emitted = _emittedRuntimeProfile(output);
        final web = FaProductConfig.fromJson(emitted);
        // The parser carries no provider field (it is the validated jsr
        // constant): parity is pinned against the emitted block verbatim.
        final emittedDrive = emitted['drive'] as Map<String, Object?>?;
        expect(
          emittedDrive?['provider'],
          desktop.driveConfig == null ? null : FaDriveConfig.jsrProvider,
          reason: name,
        );
        expect(
          web.driveConfig?.extensionId,
          desktop.driveConfig?.extensionId,
          reason: name,
        );
        expect(
          web.driveConfig?.cacheBudgetBytes,
          desktop.driveConfig?.cacheBudgetBytes,
          reason: name,
        );
        expect(web.driveEnabled, desktop.driveEnabled, reason: name);
      }
    });

    test('AC4: declared-but-invalid drive blocks fail the branded build '
        'BEFORE Flutter runs; nothing is written to the output dir', () async {
      final variants = <String, Object?>{
        'non-map block': 'jsr',
        'missing provider': {'extensionId': 'ain.drive'},
        'non-jsr provider': {'provider': 'webdav', 'extensionId': 'ain.drive'},
        'empty extensionId': {'provider': 'jsr', 'extensionId': ''},
        'url-shaped extensionId': {
          'provider': 'jsr',
          'extensionId': 'https://evil.example/drive',
        },
        'credential-shaped extensionId': {
          'provider': 'jsr',
          'extensionId': 'sk-0123456789abcdef',
        },
        'aws-key-shaped extensionId': {
          'provider': 'jsr',
          'extensionId': '[REDACTED:AWS-Access-Key]',
        },
        'whitespace extensionId': {
          'provider': 'jsr',
          'extensionId': 'ain drive',
        },
        'zero cacheBudgetBytes': {...validDrive, 'cacheBudgetBytes': 0},
        'negative cacheBudgetBytes': {...validDrive, 'cacheBudgetBytes': -5},
        'non-int cacheBudgetBytes': {
          ...validDrive,
          'cacheBudgetBytes': '200MiB',
        },
        'double cacheBudgetBytes': {...validDrive, 'cacheBudgetBytes': 1.5},
      };
      var variant = '';
      for (final entry in variants.entries) {
        variant = entry.key;
        profile.writeAsStringSync(jsonEncode(driveProfile(drive: entry.value)));
        final output =
            '${temp.path}/rejected-${variants.keys.toList().indexOf(entry.key)}';
        var called = false;
        await expectLater(
          buildCachedProductWeb(
            profilePath: profile.path,
            assetsPath: assets.path,
            outputPath: output,
            builder: (path) async => called = true,
          ),
          throwsFormatException,
          reason: variant,
        );
        expect(called, isFalse, reason: variant);
        expect(Directory(output).existsSync(), isFalse, reason: variant);
      }
    });

    test('AC4: the failure message names the offending key and the '
        'accepted shape', () async {
      Future<String> message(Object? drive) async {
        profile.writeAsStringSync(jsonEncode(driveProfile(drive: drive)));
        try {
          await buildCachedProductWeb(
            profilePath: profile.path,
            assetsPath: assets.path,
            outputPath: '${temp.path}/message',
            builder: (path) async => _fixtureShell(Directory(path)),
          );
        } on FormatException catch (error) {
          return error.message;
        }
        fail('invalid drive block built');
      }

      expect(await message('jsr'), contains('drive'));
      expect(await message('jsr'), contains('map'));
      expect(await message({'provider': 'webdav'}), contains('drive.provider'));
      expect(await message({'provider': 'webdav'}), contains('"jsr"'));
      final extensionIdMessage = await message({
        'provider': 'jsr',
        'extensionId': 'https://evil.example/drive',
      });
      expect(extensionIdMessage, contains('drive.extensionId'));
      expect(extensionIdMessage, contains('://'));
      final budgetMessage = await message({
        'provider': 'jsr',
        'extensionId': 'ain.drive',
        'cacheBudgetBytes': 0,
      });
      expect(budgetMessage, contains('drive.cacheBudgetBytes'));
      expect(budgetMessage, contains('positive'));
    });

    test(
      'IT-2: validate-only rejects an invalid drive block before Flutter',
      () async {
        profile.writeAsStringSync(
          jsonEncode(driveProfile(drive: malformedDrive)),
        );
        var called = false;
        await expectLater(
          buildCachedProductWeb(
            profilePath: profile.path,
            assetsPath: assets.path,
            outputPath: '${temp.path}/not-built',
            validateOnly: true,
            builder: (path) async => called = true,
          ),
          throwsFormatException,
        );
        expect(called, isFalse);
      },
    );

    test('IT-1: validate-only accepts a valid drive profile', () async {
      profile.writeAsStringSync(jsonEncode(driveProfile()));
      var called = false;
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: '${temp.path}/not-built',
        validateOnly: true,
        builder: (path) async => called = true,
      );
      expect(called, isFalse);
    });

    test('E9: the shared malformed block fails the build but drops at '
        'runtime with a warning', () async {
      // Build side (AC4): refused before Flutter.
      profile.writeAsStringSync(
        jsonEncode(driveProfile(drive: malformedDrive)),
      );
      await expectLater(
        buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: '${temp.path}/rejected-e9',
          builder: (path) async => _fixtureShell(Directory(path)),
        ),
        throwsFormatException,
      );
      expect(Directory('${temp.path}/rejected-e9').existsSync(), isFalse);

      // Runtime side (AC7): the same block injected into an otherwise
      // valid emitted profile is DROPPED with a fa.product warning — the
      // shell never crashes on a tampered block.
      profile.writeAsStringSync(jsonEncode(driveProfile()));
      final output = '${temp.path}/tampered-e9';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final tampered = _emittedRuntimeProfile(output)
        ..['drive'] = malformedDrive;
      final warnings = <String>[];
      final config = FaProductConfig.fromJson(
        tampered,
        onWarning: warnings.add,
      );
      expect(config.driveConfig, isNull);
      expect(config.driveEnabled, isFalse);
      expect(warnings, isNotEmpty);
      expect(warnings.join('\n'), contains('drive.provider'));
    });

    test('AC5: the emitted drive value never carries an endpoint or a '
        'credential', () async {
      profile.writeAsStringSync(jsonEncode(driveProfile()));
      final output = '${temp.path}/drive-scan';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final emitted = _emittedRuntimeProfile(output);
      // Precondition: the block must actually be emitted, or the scan
      // below would pass vacuously on a dropped drive feature.
      expect(emitted['drive'], isNotNull);
      final driveValue = jsonEncode(emitted['drive']);
      for (final needle in [
        'http://',
        'https://',
        'ws://',
        'wss://',
        '://',
        'sk-',
        'AKIA',
        'ghp_',
        'github_pat_',
        'Bearer ',
        '[REDACTED:',
      ]) {
        expect(driveValue.contains(needle), isFalse, reason: needle);
      }
    });

    test('E7: the emitted drive block is identical with and without a '
        'subpath base href', () async {
      profile.writeAsStringSync(jsonEncode(driveProfile()));
      final plain = '${temp.path}/base-less';
      final subpath = '${temp.path}/base-href';
      // The real stock index carries the base-href seam the fixture shell
      // lacks.
      await buildFromRealIndex(plain);
      await buildFromRealIndex(subpath, baseHref: '/agent/');
      expect(
        _emittedRuntimeProfile(subpath)['drive'],
        _emittedRuntimeProfile(plain)['drive'],
      );
    });

    test('AC7/UT-5: the stock shell publishes a null profile — stock Fa '
        'never renders drive, a drive-only tamper fails closed', () {
      // The stock web shell ships the null sentinel (the branded build
      // replaces the file wholesale): the web decoder maps it to stock.
      expect(
        File('flutter_app/web/product_config.js').readAsStringSync(),
        contains('window.__faProductProfile = null;'),
      );
      expect(FaProductConfig.stock.driveConfig, isNull);
      expect(FaProductConfig.stock.driveEnabled, isFalse);
      // Injecting a bare drive block into the stock sentinel cannot
      // resurrect a drive-ful stock config: the loader's decoder fails
      // closed (FormatException) instead of presenting a stock-looking
      // drive-ful Fa.
      expect(
        () => FaProductConfig.fromJson({'drive': validDrive}),
        throwsFormatException,
      );
    });
  });

  group('gh-2647: the driveSync block rides the emitted profile', () {
    // The AC1 AIN-shaped block: exactly the four public fields of the
    // gh-2618 contract — the emitted shape IS the parsed shape (one
    // parser, two readers, no second schema).
    const validDriveSync = {
      'endpoint': 'https://api.example',
      'mode': 'lazy',
      'cacheBudgetBytes': 52428800,
      'maxFileBytes': 4294967296,
    };
    // E9: one shared malformed fixture drives BOTH sides of the contract —
    // the strict branded build refuses it while a runtime tamper drops it
    // with a warning and boot proceeds (the gh-258 split, mirrored).
    const malformedDriveSync = {
      'endpoint': 'http://api.example',
      'mode': 'lazy',
    };

    Map<String, Object?> driveSyncProfile({
      Object? driveSync,
      List<String>? flags,
      bool autoResolve = false,
    }) => _profile()
      ..['featureFlags'] = flags ?? ['driveSync']
      ..['driveSync'] = driveSync ?? validDriveSync
      ..['driveAutoResolve'] = autoResolve;

    test(
      'AC1: a declared block round-trips into the emitted profile with '
      'exactly its four public fields and enables the slot at runtime',
      () async {
        profile.writeAsStringSync(
          jsonEncode(driveSyncProfile(autoResolve: true)),
        );
        final output = '${temp.path}/drive-sync-web';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final runtime = _emittedRuntimeProfile(output);
        // Map equality pins the exact four-field shape: no second-schema
        // field can ride the block.
        expect(runtime['driveSync'], {
          'endpoint': 'https://api.example',
          'mode': 'lazy',
          'cacheBudgetBytes': 52428800,
          'maxFileBytes': 4294967296,
        });
        final staged =
            jsonDecode(File('$output/product_config.json').readAsStringSync())
                as Map<String, Object?>;
        expect(staged['driveSync'], runtime['driveSync']);
        // E2E-1 at VM level: the staged profile script parses through the
        // same decoder tail the web shell uses (FaProductConfig.fromJson)
        // and flips the driveSync slot on — desktop parity.
        final webConfig = FaProductConfig.fromJson(runtime);
        expect(
          webConfig.driveSyncConfig?.endpoint.toString(),
          'https://api.example',
        );
        expect(webConfig.driveSyncConfig?.mode, DriveSyncMode.lazy);
        expect(webConfig.driveSyncConfig?.cacheBudgetBytes, 52428800);
        expect(webConfig.driveSyncConfig?.maxFileBytes, 4294967296);
        expect(webConfig.driveSyncEnabled, isTrue);
        expect(runtime['driveAutoResolve'], isTrue);
        expect(webConfig.driveAutoResolve, isTrue);
      },
    );

    test('AC2/E1/E2/E4: the emitted profile is semantically identical to '
        'the desktop parse over the declared-block corpus', () async {
      final corpus = <String, Map<String, Object?>>{
        'explicit lazy': driveSyncProfile(),
        'eager mode (E1)': driveSyncProfile(
          driveSync: {...validDriveSync, 'mode': 'eager'},
        ),
        // Absent mode keeps the parser's lazy default; the emitted block
        // still spells it out (serialized parsed config, not the raw
        // declaration).
        'absent mode (E2)': driveSyncProfile(
          driveSync: {
            'endpoint': 'https://api.example',
            'cacheBudgetBytes': 52428800,
            'maxFileBytes': 4294967296,
          },
        ),
        'default budgets': driveSyncProfile(
          driveSync: {'endpoint': 'https://api.example', 'mode': 'eager'},
        ),
        // E4: the parser declares no ceiling — the build must not invent
        // one; a large positive int pins the parser's answer.
        'large positive budgets (E4)': driveSyncProfile(
          driveSync: {
            'endpoint': 'https://api.example',
            'mode': 'lazy',
            'cacheBudgetBytes': 10 * 1024 * 1024 * 1024,
            'maxFileBytes': 8 * 1024 * 1024 * 1024,
          },
        ),
      };
      var name = '';
      for (final entry in corpus.entries) {
        name = entry.key;
        profile.writeAsStringSync(jsonEncode(entry.value));
        final output =
            '${temp.path}/sync-parity-${corpus.keys.toList().indexOf(name)}';
        await buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: output,
          builder: (path) async => _fixtureShell(Directory(path)),
        );
        final desktop = FaProductConfig.fromJson(entry.value);
        final emitted = _emittedRuntimeProfile(output);
        final web = FaProductConfig.fromJson(emitted);
        expect(
          web.driveSyncConfig?.endpoint,
          desktop.driveSyncConfig?.endpoint,
          reason: name,
        );
        expect(
          web.driveSyncConfig?.mode,
          desktop.driveSyncConfig?.mode,
          reason: name,
        );
        expect(
          web.driveSyncConfig?.cacheBudgetBytes,
          desktop.driveSyncConfig?.cacheBudgetBytes,
          reason: name,
        );
        expect(
          web.driveSyncConfig?.maxFileBytes,
          desktop.driveSyncConfig?.maxFileBytes,
          reason: name,
        );
        expect(web.driveSyncEnabled, desktop.driveSyncEnabled, reason: name);
      }
    });

    test('AC3: driveSync-less profiles emit no driveSync key', () async {
      final output = '${temp.path}/drive-sync-less-web';
      await buildCachedProductWeb(
        profilePath: profile.path, // _profile() declares no driveSync
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final runtime = _emittedRuntimeProfile(output);
      expect(runtime.containsKey('driveSync'), isFalse);
      expect(FaProductConfig.fromJson(runtime).driveSyncConfig, isNull);
    });

    test(
      'AC4: declared-but-invalid driveSync blocks fail the branded '
      'build BEFORE Flutter runs; nothing is written to the output dir',
      () async {
        final variants = <String, Object?>{
          'non-map block': 'https://api.example',
          'missing endpoint': {'mode': 'lazy'},
          'empty endpoint': {...validDriveSync, 'endpoint': ''},
          'non-string endpoint': {...validDriveSync, 'endpoint': 42},
          'unparsable endpoint': {...validDriveSync, 'endpoint': '::not a uri'},
          'cleartext http endpoint': malformedDriveSync,
          'ftp endpoint': {...validDriveSync, 'endpoint': 'ftp://api.example'},
          'non-bool-truthy mode': {...validDriveSync, 'mode': 'hybrid'},
          'non-string mode': {...validDriveSync, 'mode': 3},
          'zero cacheBudgetBytes': {...validDriveSync, 'cacheBudgetBytes': 0},
          'negative maxFileBytes': {...validDriveSync, 'maxFileBytes': -5},
          'non-int cacheBudgetBytes': {
            ...validDriveSync,
            'cacheBudgetBytes': '50MiB',
          },
          'double maxFileBytes': {...validDriveSync, 'maxFileBytes': 1.5},
        };
        var variant = '';
        for (final entry in variants.entries) {
          variant = entry.key;
          profile.writeAsStringSync(
            jsonEncode(driveSyncProfile(driveSync: entry.value)),
          );
          final output =
              '${temp.path}/sync-rejected-${variants.keys.toList().indexOf(entry.key)}';
          var called = false;
          await expectLater(
            buildCachedProductWeb(
              profilePath: profile.path,
              assetsPath: assets.path,
              outputPath: output,
              builder: (path) async => called = true,
            ),
            throwsFormatException,
            reason: variant,
          );
          expect(called, isFalse, reason: variant);
          expect(Directory(output).existsSync(), isFalse, reason: variant);
        }
      },
    );

    test('AC4: the failure message names the offending key and the '
        'accepted shape', () async {
      Future<String> message(Object? driveSync) async {
        profile.writeAsStringSync(
          jsonEncode(driveSyncProfile(driveSync: driveSync)),
        );
        try {
          await buildCachedProductWeb(
            profilePath: profile.path,
            assetsPath: assets.path,
            outputPath: '${temp.path}/sync-message',
            builder: (path) async => _fixtureShell(Directory(path)),
          );
        } on FormatException catch (error) {
          return error.message;
        }
        fail('invalid driveSync block built');
      }

      expect(await message('https://api.example'), contains('driveSync'));
      expect(await message('https://api.example'), contains('map'));
      final endpointMessage = await message(malformedDriveSync);
      expect(endpointMessage, contains('driveSync.endpoint'));
      expect(endpointMessage, contains('HTTPS'));
      final modeMessage = await message({...validDriveSync, 'mode': 'hybrid'});
      expect(modeMessage, contains('driveSync.mode'));
      expect(modeMessage, contains('lazy'));
      final budgetMessage = await message({
        ...validDriveSync,
        'cacheBudgetBytes': 0,
      });
      expect(budgetMessage, contains('driveSync.cacheBudgetBytes'));
      expect(budgetMessage, contains('positive'));
    });

    test('IT-1/IT-2: validate-only accepts a valid driveSync profile and '
        'rejects an invalid one before Flutter', () async {
      profile.writeAsStringSync(jsonEncode(driveSyncProfile()));
      var called = false;
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: '${temp.path}/sync-validate-ok',
        validateOnly: true,
        builder: (path) async => called = true,
      );
      expect(called, isFalse);

      profile.writeAsStringSync(
        jsonEncode(driveSyncProfile(driveSync: malformedDriveSync)),
      );
      await expectLater(
        buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: '${temp.path}/sync-validate-bad',
          validateOnly: true,
          builder: (path) async => called = true,
        ),
        throwsFormatException,
      );
      expect(called, isFalse);
    });

    test('E9: the shared malformed block fails the build but drops at '
        'runtime with a warning', () async {
      // Build side (AC4): refused before Flutter.
      profile.writeAsStringSync(
        jsonEncode(driveSyncProfile(driveSync: malformedDriveSync)),
      );
      await expectLater(
        buildCachedProductWeb(
          profilePath: profile.path,
          assetsPath: assets.path,
          outputPath: '${temp.path}/sync-rejected-e9',
          builder: (path) async => _fixtureShell(Directory(path)),
        ),
        throwsFormatException,
      );
      expect(Directory('${temp.path}/sync-rejected-e9').existsSync(), isFalse);

      // Runtime side (AC7): the same block injected into an otherwise
      // valid emitted profile is DROPPED with a fa.product warning — the
      // shell never crashes on a tampered block.
      profile.writeAsStringSync(jsonEncode(driveSyncProfile()));
      final output = '${temp.path}/sync-tampered-e9';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final tampered = _emittedRuntimeProfile(output)
        ..['driveSync'] = malformedDriveSync;
      final warnings = <String>[];
      final config = FaProductConfig.fromJson(
        tampered,
        onWarning: warnings.add,
      );
      expect(config.driveSyncConfig, isNull);
      expect(config.driveSyncEnabled, isFalse);
      expect(warnings, isNotEmpty);
      expect(warnings.join('\n'), contains('driveSync.endpoint'));
    });
  });

  group('gh-2672: the sessionAdopt block rides the emitted profile', () {
    // The gh-2657 AIN-shaped contract: exactly the three public fields of
    // HostSessionAdoptConfig — the emitted shape IS the parsed shape (one
    // parser, two readers, no second schema).
    const validAdopt = {
      'storage': 'localStorage',
      'accessKey': 'flutter.ainAccess',
      'refreshKey': 'flutter.ainRefresh',
    };
    const malformedAdopt = {
      'storage': 'sessionStorage',
      'accessKey': 'flutter.ainAccess',
      'refreshKey': 'flutter.ainRefresh',
    };

    Map<String, Object?> adoptProfile({Object? sessionAdopt}) => _profile(
      hostConnection: true,
      mutate: (section) {
        if (sessionAdopt == null) return section;
        return (section! as Map<String, Object?>)
          ..['sessionAdopt'] = sessionAdopt;
      },
    );

    test('AC1: a declared block round-trips into the emitted profile with '
        'exactly its three public fields and parses at runtime', () async {
      profile.writeAsStringSync(
        jsonEncode(adoptProfile(sessionAdopt: validAdopt)),
      );
      final output = '${temp.path}/adopt-web';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final runtime = _emittedRuntimeProfile(output);
      final host = runtime['hostConnection'] as Map<String, Object?>;
      // Map equality pins the exact three-field shape: no second-schema
      // field can ride the block.
      expect(host['sessionAdopt'], {
        'storage': 'localStorage',
        'accessKey': 'flutter.ainAccess',
        'refreshKey': 'flutter.ainRefresh',
      });
      final staged =
          jsonDecode(File('$output/product_config.json').readAsStringSync())
              as Map<String, Object?>;
      expect(
        (staged['hostConnection'] as Map<String, Object?>)['sessionAdopt'],
        host['sessionAdopt'],
      );
      expect(
        File('$output/product_config.js').readAsStringSync(),
        contains('"sessionAdopt"'),
      );
      // E2E-1 at VM level: the staged profile script parses through the
      // same decoder the web shell uses (FaProductConfig.fromJson) and
      // the adoption contract survives the round trip.
      final web = FaProductConfig.fromJson(runtime);
      expect(web.hostConnection?.sessionAdopt?.storage, 'localStorage');
      expect(web.hostConnection?.sessionAdopt?.accessKey, 'flutter.ainAccess');
      expect(
        web.hostConnection?.sessionAdopt?.refreshKey,
        'flutter.ainRefresh',
      );
    });

    test('AC3: adopt-less profiles emit no sessionAdopt key', () async {
      profile.writeAsStringSync(jsonEncode(adoptProfile()));
      final output = '${temp.path}/adopt-less-web';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      final host =
          _emittedRuntimeProfile(output)['hostConnection']
              as Map<String, Object?>;
      expect(host.containsKey('sessionAdopt'), isFalse);
      // The verbatim-map emission test in the hostConnection group pins
      // the byte-stable stock shape for this same fixture.
      expect(
        FaProductConfig.fromJson(
          _emittedRuntimeProfile(output),
        ).hostConnection?.sessionAdopt,
        isNull,
      );
    });

    test(
      'AC4: declared-but-invalid sessionAdopt blocks fail the branded '
      'build BEFORE Flutter runs; nothing is written to the output dir',
      () async {
        final variants = <String, Object?>{
          'non-map block': 'localStorage',
          'wrong storage kind': malformedAdopt,
          'missing accessKey': {'storage': 'localStorage', 'refreshKey': 'k'},
          'missing refreshKey': {'storage': 'localStorage', 'accessKey': 'k'},
          'empty accessKey': {...validAdopt, 'accessKey': ''},
          'key name with a space': {...validAdopt, 'refreshKey': 'flutter ain'},
          'non-string key name': {...validAdopt, 'accessKey': 42},
        };
        var variant = '';
        for (final entry in variants.entries) {
          variant = entry.key;
          profile.writeAsStringSync(
            jsonEncode(adoptProfile(sessionAdopt: entry.value)),
          );
          final output =
              '${temp.path}/adopt-rejected-${variants.keys.toList().indexOf(entry.key)}';
          var called = false;
          await expectLater(
            buildCachedProductWeb(
              profilePath: profile.path,
              assetsPath: assets.path,
              outputPath: output,
              builder: (path) async => called = true,
            ),
            throwsFormatException,
            reason: variant,
          );
          expect(called, isFalse, reason: variant);
          expect(Directory(output).existsSync(), isFalse, reason: variant);
        }
      },
    );
  });

  group('gh-2608 — the --ext builder input', () {
    /// A valid extension dir with a minimal manifest plus [files].
    Directory writeExt(
      String path, {
      String name = 'ain-drive',
      String version = '1.0.0',
      Map<String, Object?> capabilities = const {
        'drive': true,
        'network': true,
      },
      List<String> platforms = const ['web'],
      Map<String, String> files = const {'main.js': '// drive ext\n'},
      String? manifestOverride,
    }) {
      final dir = Directory('${temp.path}/$path')..createSync(recursive: true);
      File('${dir.path}/manifest.json').writeAsStringSync(
        manifestOverride ??
            jsonEncode({
              'name': name,
              'version': version,
              'platforms': platforms,
              'capabilities': capabilities,
            }),
      );
      for (final entry in files.entries) {
        final file = File('${dir.path}/${entry.key}');
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(entry.value);
      }
      return dir;
    }

    Future<void> buildBranded(
      String output, {
      List<String> extDirs = const [],
      bool validateOnly = false,
    }) => buildCachedProductWeb(
      profilePath: profile.path,
      assetsPath: assets.path,
      outputPath: output,
      validateOnly: validateOnly,
      extDirs: extDirs,
      builder: (path) async => _fixtureShell(Directory(path)),
    );

    test(
      'UT-build-1: --ext stages ext/<name>/ files, trust.json, and the index',
      () async {
        final ext = writeExt(
          'ext-src/drive',
          files: {'main.js': '// drive ext\n', 'assets/readme.txt': 'docs\n'},
        );
        final output = '${temp.path}/web-ext';
        await buildBranded(output, extDirs: [ext.path]);

        final stagedDir = Directory('$output/ext/ain-drive');
        expect(stagedDir.existsSync(), isTrue);
        final stagedManifest = File('${stagedDir.path}/manifest.json');
        expect(
          stagedManifest.readAsStringSync(),
          File('${ext.path}/manifest.json').readAsStringSync(),
          reason: 'staged bytes equal source bytes',
        );
        expect(
          File('${stagedDir.path}/main.js').readAsStringSync(),
          '// drive ext\n',
        );
        expect(
          File('${stagedDir.path}/assets/readme.txt').readAsStringSync(),
          'docs\n',
          reason: 'extra files stage as-is (E8, no pruning)',
        );

        // trust.json: derived capability snapshot, product source.
        final trust = TrustRecord.fromJson(
          jsonDecode(File('${stagedDir.path}/trust.json').readAsStringSync())
              as Map<String, dynamic>,
        );
        expect(trust.source, ExtTrustSource.product);
        expect(trust.sourceRef, 'host-product');
        expect(trust.capabilities, const {
          'network': true,
          'allowedCommands': <String>[],
          'keys': false,
          'fs': false,
          'tools': false,
          'menus': false,
          'drive': true,
          'hooks': <String>[],
        });
        final stagedFiles = {
          'main.js': '// drive ext\n',
          'manifest.json': File('${ext.path}/manifest.json').readAsStringSync(),
          'assets/readme.txt': 'docs\n',
        };
        expect(trust.contentSha256, stagedExtContentHash(stagedFiles));

        // The index lists exactly the staged extension.
        final index =
            jsonDecode(File('$output/ext/ext_manifest.json').readAsStringSync())
                as Map<String, dynamic>;
        expect(index['schemaVersion'], 1);
        expect(index['extensions'], [
          {'name': 'ain-drive', 'version': '1.0.0'},
        ]);
      },
    );

    test('UT-build-2: multiple --ext dirs stage name-sorted; without --ext no '
        'ext/ exists and the shell is byte-identical (AC1 REG)', () async {
      final drive = writeExt('src/drive', name: 'ain-drive');
      final guard = writeExt(
        'src/guard',
        name: 'crap-guard',
        capabilities: const {'tools': true},
        files: {'main.js': '// no drive here\n'},
      );
      final withExts = '${temp.path}/web-with';
      final withoutExts = '${temp.path}/web-without';
      await buildBranded(withExts, extDirs: [drive.path, guard.path]);
      await buildBranded(withoutExts);

      final index =
          jsonDecode(File('$withExts/ext/ext_manifest.json').readAsStringSync())
              as Map<String, dynamic>;
      expect((index['extensions'] as List).map((entry) => entry['name']), [
        'ain-drive',
        'crap-guard',
      ], reason: 'the index (and staging) is name-sorted');
      expect(
        Directory('$withExts/ext/crap-guard').existsSync(),
        isTrue,
        reason: 'the manifest name (not the source dir name) stages',
      );

      expect(
        Directory('$withoutExts/ext').existsSync(),
        isFalse,
        reason: 'AC1: without --ext nothing extension-shaped exists',
      );
      _expectSameShell(withExts, withoutExts);
    });

    test('UT-build-3: a malformed manifest fails the build before any output; '
        '--validate-only fails identically (AC2)', () async {
      final outputs = <String>[];
      for (final (label, manifestText) in <(String, String)>[
        ('bad-json', '{"name": "broken", "version": '),
        ('bad-name', jsonEncode({'name': 'Bad Name!', 'version': '1.0.0'})),
      ]) {
        final ext = writeExt('src/$label', manifestOverride: manifestText);
        final output = '${temp.path}/web-$label';

        await expectLater(
          buildBranded(output, extDirs: [ext.path]),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('manifest.json'),
            ),
          ),
          reason: 'the failure names the manifest problem',
        );
        outputs.add(output);

        await expectLater(
          buildBranded(
            '$output-validate',
            extDirs: [ext.path],
            validateOnly: true,
          ),
          throwsA(isA<FormatException>()),
          reason: '--validate-only fails identically',
        );
        outputs.add('$output-validate');
      }
      for (final output in outputs) {
        expect(
          Directory(output).existsSync(),
          isFalse,
          reason: 'no output is written when validation fails',
        );
      }

      // A missing manifest fails the same way.
      final manifestLess = Directory('${temp.path}/src/empty')..createSync();
      await expectLater(
        buildBranded('${temp.path}/web-empty', extDirs: [manifestLess.path]),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('missing manifest.json'),
          ),
        ),
      );
      expect(Directory('${temp.path}/web-empty').existsSync(), isFalse);
    });

    test(
      'E1: two --ext dirs with the same manifest name fail the build',
      () async {
        final a = writeExt('src/a', name: 'twin');
        final b = writeExt('src/b', name: 'twin');
        await expectLater(
          buildBranded('${temp.path}/web-dup', extDirs: [a.path, b.path]),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('duplicate extension name "twin"'),
            ),
          ),
        );
        expect(Directory('${temp.path}/web-dup').existsSync(), isFalse);
      },
    );

    test('--ext without --profile fails', () async {
      final ext = writeExt('src/lonely');
      await expectLater(
        buildCachedProductWeb(
          outputPath: '${temp.path}/web-stock-ext',
          extDirs: [ext.path],
          builder: (path) async => _fixtureShell(Directory(path)),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('--ext requires --profile'),
          ),
        ),
      );
    });

    test('UT-build-4: staged files are byte-scanned for token shapes; a '
        'violation fails the build (AC7)', () async {
      for (final (label, body) in <(String, String)>[
        ('bearer', 'const auth = "Bearer abc123def456";\n'),
        (
          'jwt',
          'const t = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.SflKxwRJSMeKKF2QT4f";\n',
        ),
        ('bearer-case', '// bearer  xyz\n'),
      ]) {
        final ext = writeExt('src/leaky-$label', files: {'main.js': body});
        final output = '${temp.path}/web-leaky-$label';
        await expectLater(
          buildBranded(output, extDirs: [ext.path]),
          throwsA(
            isA<FormatException>()
                .having((e) => e.message, 'message', contains('token-shaped'))
                .having(
                  (e) => e.message,
                  'names the file',
                  contains('main.js'),
                ),
          ),
          reason: 'shape "$label" must fail the build',
        );
        expect(Directory(output).existsSync(), isFalse);
      }

      // E8: the scan covers extra non-referenced files too.
      final stray = writeExt(
        'src/stray',
        files: {
          'main.js': '// clean\n',
          'notes.txt':
              'paste: eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.SflKxwRJSMeKKF2QT4f!!\n',
        },
      );
      await expectLater(
        buildBranded('${temp.path}/web-stray', extDirs: [stray.path]),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('rail app entries + panel icon staging (gh-2620, IT-STAGE-1)', () {
    Future<Map<String, Object?>> buildEmitted(
      Map<String, Object?> json,
      String name,
    ) async {
      profile.writeAsStringSync(jsonEncode(json));
      final output = '${temp.path}/$name';
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async => _fixtureShell(Directory(path)),
      );
      return jsonDecode(File('$output/product_config.json').readAsStringSync())
          as Map<String, Object?>;
    }

    test(
      'a staged svg rail icon is validated and embedded sanitized',
      () async {
        File('${temp.path}/pricing.svg').writeAsStringSync(
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'
          '<!-- build note --><path d="M1 1h4v4H1z"/></svg>',
        );
        final json = _profile()
          ..['rail'] = [
            {'type': 'brand'},
            {
              'type': 'app',
              'id': 'pricing',
              'dock': 'left',
              'icon': {'svg': 'pricing.svg'},
            },
          ];
        final emitted = await buildEmitted(json, 'branded-panels-stage');
        final rail = emitted['rail'] as List<Object?>;
        final app = rail[1] as Map<String, Object?>;
        expect(app['type'], 'app');
        expect(app['id'], 'pricing');
        expect(app['dock'], 'left');
        final icon = app['icon'] as Map<String, Object?>;
        expect(icon['svg'], contains('<path'));
        expect(icon['svg'], isNot(contains('<!--')));
        // The sanitized source rides product_config.js too (the web runtime
        // reads ONLY that profile).
        final js = File(
          '${temp.path}/branded-panels-stage/product_config.js',
        ).readAsStringSync();
        expect(js, contains('pricing'));
      },
    );

    test('a material-name rail app icon rides unvalidated as a name', () async {
      final json = _profile()
        ..['rail'] = [
          {
            'type': 'app',
            'id': 'crm',
            'dock': 'right',
            'icon': 'payments',
            'present': true,
          },
        ];
      final emitted = await buildEmitted(json, 'branded-panels-material');
      final rail = emitted['rail'] as List<Object?>;
      expect(rail.single, {
        'type': 'app',
        'id': 'crm',
        'dock': 'right',
        'icon': 'payments',
        'present': true,
      });
    });

    test(
      'a rail app title survives into the emitted runtime profile',
      () async {
        final json = _profile()
          ..['rail'] = [
            {'type': 'app', 'id': 'keys', 'title': 'Ключи', 'present': true},
          ];
        final emitted = await buildEmitted(json, 'branded-rail-app-title');
        final rail = emitted['rail'] as List<Object?>;
        expect(rail.single, {
          'type': 'app',
          'id': 'keys',
          'title': 'Ключи',
          'present': true,
        });
        expect(
          FaProductConfig.fromJson(emitted).rail!.single,
          isA<FaProductRailApp>().having((e) => e.title, 'title', 'Ключи'),
        );
      },
    );

    test('a rail balance entry rides the emitted runtime profile', () async {
      final json = _profile()
        ..['rail'] = [
          {
            'type': 'balance',
            'title': 'Баланс',
            'icon': 'payments',
            'topUpUrl': 'https://www.aiin.by/app/',
            'appId': 'balance',
          },
        ];
      final emitted = await buildEmitted(json, 'branded-rail-balance');
      expect(emitted['rail'], [
        {
          'type': 'balance',
          'title': 'Баланс',
          'icon': 'payments',
          'topUpUrl': 'https://www.aiin.by/app/',
          'appId': 'balance',
        },
      ]);
      final balance = FaProductConfig.fromJson(emitted).railBalance!;
      expect(balance.title, 'Баланс');
      expect(balance.topUpUrl, Uri.parse('https://www.aiin.by/app/'));
      expect(balance.appId, 'balance');
    });

    test(
      'a malformed staged svg fails the build with the reason (AC2)',
      () async {
        File('${temp.path}/evil.svg').writeAsStringSync(
          '<svg viewBox="0 0 24 24"><script>alert(1)</script></svg>',
        );
        final json = _profile()
          ..['rail'] = [
            {
              'type': 'app',
              'id': 'pricing',
              'icon': {'svg': 'evil.svg'},
            },
          ];
        await expectLater(
          buildEmitted(json, 'branded-panels-evil'),
          throwsA(
            predicate(
              (Object error) =>
                  error is FormatException && error.message.contains('script'),
              'FormatException naming the script rule',
            ),
          ),
        );
      },
    );

    test('an oversized inline data URI fails the 4 KiB budget', () async {
      final big =
          'data:image/svg+xml,${Uri.encodeComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'
          '<path d="${'a' * 5000}"/></svg>')}';
      final json = _profile()
        ..['rail'] = [
          {
            'type': 'app',
            'id': 'pricing',
            'icon': {'svg': big},
          },
        ];
      await expectLater(
        buildEmitted(json, 'branded-panels-big'),
        throwsA(
          predicate(
            (Object error) =>
                error is FormatException && error.message.contains('4 KiB'),
            'FormatException naming the 4 KiB budget',
          ),
        ),
      );
    });

    test(
      'an svg path escaping the profile directory fails the build',
      () async {
        final json = _profile()
          ..['rail'] = [
            {
              'type': 'app',
              'id': 'pricing',
              'icon': {'svg': '../outside.svg'},
            },
          ];
        await expectLater(
          buildEmitted(json, 'branded-panels-escape'),
          throwsFormatException,
        );
      },
    );

    test('flutterApps ride the emitted profile; stock emits neither', () async {
      final json = _profile()
        ..['panels'] = 'single'
        ..['bundledApps'] = ['pricing', 'keys']
        ..['flutterApps'] = [
          {
            'id': 'clock',
            'entry': 'clockPanelEntry',
            'title': 'Clock',
            'docks': ['left'],
            'permissions': ['storage'],
          },
        ];
      final emitted = await buildEmitted(json, 'branded-panels-flutter');
      final apps = emitted['flutterApps'] as List<Object?>;
      expect(apps, hasLength(1));
      expect((apps.single as Map<String, Object?>)['entry'], 'clockPanelEntry');
      expect(emitted['panels'], 'single');
      expect(emitted['bundledApps'], ['pricing', 'keys']);
      final plain = await buildEmitted(_profile(), 'branded-panels-plain');
      expect(plain.containsKey('flutterApps'), isFalse);
      expect(plain.containsKey('bundledApps'), isFalse);
      expect(plain.containsKey('panels'), isFalse);
    });
  });

  group('flutter bootstrap service-worker registration (reload loop)', () {
    const bootstrapWithWorker = '''if (!window._flutter) {
  window._flutter = {};
}
_flutter.buildConfig = {};

_flutter.loader.load({
  serviceWorkerSettings: {
    serviceWorkerVersion: "2270069268" /* Flutter's service worker is deprecated and will be removed in a future Flutter release. */
  }
});
''';

    Future<String> buildWithBootstrap(String output, String bootstrap) async {
      await buildCachedProductWeb(
        profilePath: profile.path,
        assetsPath: assets.path,
        outputPath: output,
        builder: (path) async {
          final shell = _fixtureShell(Directory(path));
          File(
            '${shell.path}/flutter_bootstrap.js',
          ).writeAsStringSync(bootstrap);
        },
      );
      return File('$output/flutter_bootstrap.js').readAsStringSync();
    }

    test(
      'the branded shell stops re-registering the kill-switch worker',
      () async {
        final bootstrap = await buildWithBootstrap(
          '${temp.path}/web-sw',
          bootstrapWithWorker,
        );
        expect(bootstrap, isNot(contains('serviceWorkerSettings')));
        expect(bootstrap, contains('_flutter.loader.load({'));
        expect(bootstrap, contains('_flutter.buildConfig'));
      },
    );

    test('an unrecognized service-worker block fails the build', () async {
      await expectLater(
        buildWithBootstrap(
          '${temp.path}/web-sw-bad',
          '_flutter.loader.load({ serviceWorkerSettings: { ops } });\n',
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('a bootstrap without the block is left untouched', () async {
      const plain = '_flutter.loader.load();\n';
      expect(
        await buildWithBootstrap('${temp.path}/web-sw-plain', plain),
        plain,
      );
    });
  });
}

/// Byte-stability snapshot (AC3): the branded drive-less profile script
/// exactly as it shipped before gh-258 — no `drive` key, no reordering.
const _preGh258ProductConfigJs = '''
window.__faProductProfile = {"productId":"host-product","displayName":"Host & Workspace","description":"A host-owned & private workspace","brandAssets":{"icon192":"icons/Icon-192.png","icon512":"icons/Icon-512.png","maskable192":"icons/Icon-maskable-192.png","maskable512":"icons/Icon-maskable-512.png","favicon":"favicon.png","splash":"splash.png"},"themePackId":"host-theme","themePack":{"name":"Host Theme","version":"1.0.0","colors":{"dark":{"accent":"#2E7D32"}}},"authEndpoint":"https://auth.example/authorize","apiEndpoint":"https://api.example/v1","driveEndpoint":"https://drive.example/v1","sessionEndpoint":"https://sessions.example/v1","oauthCallback":"https://app.example/oauth/callback","defaultProviderKey":"aiin","localeStorageKey":"host_lang","legalLinks":{"privacy":"https://legal.example/privacy"},"featureFlags":["cloudSync"],"driveAliases":[],"storageSchemaVersion":1};
window.__faProductStorageNamespace = "fa-product:host-product:schema:1";
''';

/// The runtime profile the staged `product_config.js` publishes on
/// `window.__faProductProfile` — the ONLY profile the web app reads.
Map<String, Object?> _emittedRuntimeProfile(String output) {
  final script = File('$output/product_config.js').readAsStringSync();
  final encoded = RegExp(
    r'window.__faProductProfile = (.*);',
  ).firstMatch(script)!.group(1)!;
  return jsonDecode(encoded) as Map<String, Object?>;
}

Map<String, Object?> _profile({
  bool hostConnection = false,
  Object? Function(Object? section)? mutate,
}) {
  final json = <String, Object?>{
    'productId': 'host-product',
    'displayName': 'Host & Workspace',
    'description': 'A host-owned & private workspace',
    'themePackId': 'host-theme',
    'themePack': {
      'name': 'Host Theme',
      'version': '1.0.0',
      'colors': {
        'dark': {'accent': '#2E7D32'},
      },
    },
    'authEndpoint': 'https://auth.example/authorize',
    'apiEndpoint': 'https://api.example/v1',
    'driveEndpoint': 'https://drive.example/v1',
    'sessionEndpoint': 'https://sessions.example/v1',
    'oauthCallback': 'https://app.example/oauth/callback',
    'defaultProviderKey': 'aiin',
    'localeStorageKey': 'host_lang',
    'legalLinks': {'privacy': 'https://legal.example/privacy'},
    'featureFlags': hostConnection ? <String>[] : ['cloudSync'],
    'brandAssets': {
      'icon192': 'icon-192.png',
      'icon512': 'icon-512.png',
      'favicon': 'favicon.png',
      'splash': 'splash.png',
    },
  };
  if (hostConnection) {
    var section = <String, Object?>{
      'name': 'Host',
      'baseUrl': 'https://api.example/v1',
      'sessionBridge': {'storage': 'localStorage', 'key': 'host_agent_session'},
      'defaultModel': 'host/flash',
      'modelRoles': {'default': 'host/flash', 'smol': 'host/flash'},
      'mediaSlots': {
        'imageGeneration': {'model': 'host/image_gen'},
      },
      'quota': {'status': 429, 'errorCode': 'limit_reached'},
    };
    if (mutate != null) {
      final mutated = mutate(section);
      if (mutated is Map<String, Object?>) section = mutated;
    }
    json['hostConnection'] = section;
    json['customTools'] = [
      {
        'name': 'aiin_tools',
        'description': 'AIN account and model API',
        'module': 'assets/custom_tools/aiin_tools.js',
        'parameters': {'type': 'object'},
      },
    ];
  }
  return json;
}

void _writeAssets(Directory root) {
  File('${root.path}/icon-192.png').writeAsBytesSync(_png(192));
  File('${root.path}/icon-512.png').writeAsBytesSync(_png(512));
  File('${root.path}/favicon.png').writeAsBytesSync(_png(64));
  File('${root.path}/splash.png').writeAsBytesSync(_png(128));
}

List<int> _png(int size) {
  final bytes = List<int>.filled(45, 0);
  bytes.setRange(0, 8, [137, 80, 78, 71, 13, 10, 26, 10]);
  bytes.setRange(8, 12, [0, 0, 0, 13]);
  bytes.setRange(12, 16, ascii.encode('IHDR'));
  bytes.setRange(16, 20, [size >> 24, size >> 16, size >> 8, size & 255]);
  bytes.setRange(20, 24, [size >> 24, size >> 16, size >> 8, size & 255]);
  bytes[24] = 8;
  bytes[25] = 6;
  bytes.setRange(37, 41, ascii.encode('IEND'));
  return bytes;
}

Directory _fixtureShell(Directory directory) {
  directory.createSync(recursive: true);
  Directory('${directory.path}/icons').createSync();
  File('${directory.path}/index.html').writeAsStringSync('''<!DOCTYPE html>
<html><head>
<meta name="description" content="Stock Fa">
<meta name="apple-mobile-web-app-title" content="Fa">
<title>Fa</title>
</head><body>
<script src="fs_store.js"></script>
<script src="flutter_bootstrap.js" async></script>
</body></html>''');
  File('${directory.path}/manifest.json').writeAsStringSync('{"name":"Fa"}');
  File('${directory.path}/flutter_service_worker.js').writeAsStringSync(
    "var cacheName = 'flutter-app';\n"
    "self.addEventListener('activate', function() {\n"
    "  caches.keys().then(function(keys) { keys.forEach(function(key) {\n"
    "    if (key !== cacheName) { return caches.delete(key); }\n"
    "  }); });\n"
    "});\n",
  );
  return directory;
}

/// Every non-`ext/` file of the two outputs must be byte-identical, and the
/// `--ext`-less one must carry nothing extension-shaped (AC1 REG).
void _expectSameShell(String withExts, String withoutExts) {
  Map<String, List<int>> collect(String root) {
    final files = <String, List<int>>{};
    for (final entity in Directory(root).listSync(recursive: true)) {
      if (entity is! File) continue;
      files[entity.path.substring(root.length)] = entity.readAsBytesSync();
    }
    return files;
  }

  final a = collect(withExts);
  final b = collect(withoutExts);
  final shellFiles = a.keys.where((path) => !path.startsWith('/ext')).toList()
    ..sort();
  for (final path in shellFiles) {
    expect(b[path], a[path], reason: 'shell file $path identical');
  }
  expect(b.keys.where((path) => path.startsWith('/ext')), isEmpty);
}
