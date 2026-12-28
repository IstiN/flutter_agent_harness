import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

/// Package configuration for compiling the Drive worker.
///
/// The worker lives in the Flutter app and imports its pure-Dart sandbox.
/// Production builds use the app's resolved packages. Dart-only CI jobs do
/// not install Flutter, so they get a configuration based on the root
/// packages plus the app and the locked pure-Dart dependencies it needs.
class DriveWorkerPackages {
  DriveWorkerPackages(this.path, [this._temporary]);

  final String path;
  final Directory? _temporary;

  void dispose() {
    final dir = _temporary;
    if (dir != null && dir.existsSync()) dir.deleteSync(recursive: true);
  }
}

Future<DriveWorkerPackages> resolveDriveWorkerPackages() async {
  final appConfig = File('flutter_app/.dart_tool/package_config.json').absolute;
  if (appConfig.existsSync()) {
    return DriveWorkerPackages(appConfig.path);
  }

  final rootConfig = File('.dart_tool/package_config.json').absolute;
  final root = _readConfig(rootConfig);
  final packages = _absolutePackages(rootConfig, root);
  final appLib = Directory('flutter_app/lib').absolute.uri;
  packages['fa'] = {
    'name': 'fa',
    'rootUri': Directory('flutter_app').absolute.uri.toString(),
    'packageUri': 'lib/',
    'languageVersion': _appLanguageVersion(),
  };

  final missing = _missingAppPackages(packages, appLib);
  final temp = Directory.systemTemp.createTempSync('fa-drive-worker-packages-');
  try {
    if (missing.isNotEmpty) {
      final extra = await _resolveMissing(temp, missing);
      for (final entry in extra.entries) {
        packages.putIfAbsent(entry.key, () => entry.value);
      }
    }
    final config = File('${temp.path}/package_config.json');
    config.writeAsStringSync(
      jsonEncode({'configVersion': 2, 'packages': packages.values.toList()}),
    );
    stderr.writeln(
      '[drive-worker] using Dart-only package config; '
      'resolved app dependencies: ${(missing.toList()..sort()).join(', ')}',
    );
    return DriveWorkerPackages(config.path, temp);
  } catch (_) {
    temp.deleteSync(recursive: true);
    rethrow;
  }
}

Map<String, Object?> _readConfig(File file) =>
    (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>();

Map<String, Map<String, Object?>> _absolutePackages(
  File file,
  Map<String, Object?> config,
) {
  final result = <String, Map<String, Object?>>{};
  for (final raw in config['packages']! as List) {
    final package = (raw as Map).cast<String, Object?>();
    final rootUri = file.uri.resolve(package['rootUri']! as String);
    result[package['name']! as String] = {
      ...package,
      'rootUri': rootUri.toString(),
    };
  }
  return result;
}

String _appLanguageVersion() {
  final pubspec =
      loadYaml(File('flutter_app/pubspec.yaml').readAsStringSync()) as YamlMap;
  final sdk = (pubspec['environment'] as YamlMap)['sdk'] as String;
  final match = RegExp(r'(\d+)\.(\d+)').firstMatch(sdk);
  if (match == null) {
    throw FormatException('Cannot determine Flutter app language version', sdk);
  }
  return '${match.group(1)}.${match.group(2)}';
}

final _directive = RegExp(
  r'''^\s*(?:import|export|part)\s+(?!of\b)([^;]+);''',
  multiLine: true,
);
final _quoted = RegExp(r'''['"]([^'"]+)['"]''');

/// Finds packages imported by the app's portion of the worker import graph
/// that the root package configuration cannot resolve.
Set<String> _missingAppPackages(
  Map<String, Map<String, Object?>> packages,
  Uri appLib,
) {
  final missing = <String>{};
  final start = appLib.resolve('workers/fah_runtime_worker.dart');
  final queue = <Uri>[start];
  final seen = <String>{start.toString()};

  void enqueue(Uri uri) {
    if (uri.toString().startsWith(appLib.toString()) &&
        seen.add(uri.toString())) {
      queue.add(uri);
    }
  }

  for (var i = 0; i < queue.length; i++) {
    final uri = queue[i];
    final file = File.fromUri(uri);
    if (!file.existsSync()) continue;
    final source = file
        .readAsLinesSync()
        .where((line) => !line.trimLeft().startsWith('//'))
        .join('\n');
    for (final directive in _directive.allMatches(source)) {
      for (final quoted in _quoted.allMatches(directive.group(1)!)) {
        final import = quoted.group(1)!;
        if (import.startsWith('package:')) {
          final slash = import.indexOf('/');
          final name = import.substring('package:'.length, slash);
          final package = packages[name];
          if (package == null) {
            missing.add(name);
          } else if (name == 'fa') {
            enqueue(appLib.resolve(import.substring(slash + 1)));
          }
        } else if (!import.startsWith('dart:') && import.endsWith('.dart')) {
          enqueue(uri.resolve(import).normalizePath());
        }
      }
    }
  }
  return missing;
}

Future<Map<String, Map<String, Object?>>> _resolveMissing(
  Directory temp,
  Set<String> missing,
) async {
  final lock =
      loadYaml(File('flutter_app/pubspec.lock').readAsStringSync()) as YamlMap;
  final locked = lock['packages'] as YamlMap;
  final dependencies = <String, Object?>{};
  for (final name in missing.toList()..sort()) {
    final entry = locked[name] as YamlMap?;
    if (entry == null) {
      throw FormatException(
        'Drive worker package $name is not pinned in flutter_app/pubspec.lock',
      );
    }
    dependencies[name] = _lockedDependency(name, entry);
  }

  final resolver = Directory('${temp.path}/resolver')..createSync();
  File('${resolver.path}/pubspec.yaml').writeAsStringSync(
    jsonEncode({
      'name': 'fa_drive_worker_dependencies',
      'publish_to': 'none',
      'environment': {'sdk': '>=3.12.0 <4.0.0'},
      'dependencies': dependencies,
    }),
  );
  // Prefer the cache so offline builds work; fetch only when it is cold.
  var result = await Process.run('dart', [
    'pub',
    'get',
    '--offline',
  ], workingDirectory: resolver.path);
  if (result.exitCode != 0) {
    stderr.writeln(
      '[drive-worker] offline dependency resolution failed; retrying online',
    );
    result = await Process.run('dart', [
      'pub',
      'get',
    ], workingDirectory: resolver.path);
  }
  if (result.exitCode != 0) {
    throw ProcessException(
      'dart pub get',
      [],
      'Could not resolve Drive worker dependencies:\n'
          '${result.stdout}\n${result.stderr}',
      result.exitCode,
    );
  }
  final file = File('${resolver.path}/.dart_tool/package_config.json');
  final resolved = _absolutePackages(file, _readConfig(file));
  resolved.remove('fa_drive_worker_dependencies');
  return resolved;
}

Object _lockedDependency(String name, YamlMap entry) {
  final source = entry['source'];
  final description = entry['description'];
  final version = entry['version'] as String;
  switch (source) {
    case 'hosted':
      final desc = description as YamlMap;
      final url = desc['url'] as String;
      if (url == 'https://pub.dev') return version;
      return {
        'hosted': {'name': name, 'url': url},
        'version': version,
      };
    case 'git':
      final desc = description as YamlMap;
      final path = desc['path'] as String?;
      return {
        'git': {
          'url': desc['url'],
          'ref': desc['resolved-ref'] ?? desc['ref'],
          if (path != null && path != '.') 'path': path,
        },
      };
    case 'path':
      final desc = description as YamlMap;
      final path = desc['path'] as String;
      final uri = desc['relative'] == true
          ? Directory('flutter_app').absolute.uri.resolve(path)
          : Uri.file(path);
      return {'path': uri.toFilePath()};
    default:
      throw FormatException(
        'Drive worker package $name has unsupported source $source',
      );
  }
}
