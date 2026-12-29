import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_manifest.dart';
import 'package:flutter_agent_harness/src/js_ext/trust.dart';

import 'drive_worker_packages.dart';

/// Builds stock Fa, or a branded static web shell from a host-owned profile.
///
/// Product files never enter the harness source tree. Branded builds validate
/// every profile/asset before Flutter runs and publish atomically only after
/// the shell, manifest, splash and storage namespaces are fully staged.
Future<void> main(List<String> args) async {
  String? value(String name) {
    final index = args.indexOf(name);
    if (index < 0) return null;
    if (index + 1 >= args.length) {
      throw FormatException('$name requires a value');
    }
    return args[index + 1];
  }

  // Every value of a repeatable flag, in argument order (--ext, gh-2608).
  List<String> values(String name) {
    final result = <String>[];
    for (var i = 0; i < args.length; i++) {
      if (args[i] != name) continue;
      if (i + 1 >= args.length) {
        throw FormatException('$name requires a value');
      }
      result.add(args[++i]);
    }
    return result;
  }

  final validateOnly = args.contains('--validate-only');
  await buildProductWeb(
    profilePath: value('--profile'),
    assetsPath: value('--assets'),
    outputPath: value('--output') ?? 'flutter_app/build/web',
    baseHref: value('--base-href'),
    validateOnly: validateOnly,
    extDirs: values('--ext'),
  );
}

typedef FlutterWebBuild = Future<void> Function(String outputPath);
typedef FinalRename = Directory Function(Directory staging, String outputPath);
typedef WorkerCompile = Future<void> Function(String outputPath);

Future<void> buildProductWeb({
  String? profilePath,
  String? assetsPath,
  String outputPath = 'flutter_app/build/web',
  String? baseHref,
  bool validateOnly = false,
  FlutterWebBuild? builder,
  FinalRename? finalRename,
  List<String> extDirs = const [],
  WorkerCompile? workerCompile,
}) async {
  final build = builder ?? _flutterBuild;
  if (profilePath == null) {
    if (extDirs.isNotEmpty) {
      throw const FormatException(
        '--ext requires --profile: extensions are product-sourced trust '
        '(gh-2608); stock Fa ships none',
      );
    }
    if (assetsPath != null) {
      throw const FormatException('--assets requires --profile');
    }
    if (baseHref != null) {
      throw const FormatException('--base-href requires --profile');
    }
    if (!validateOnly) {
      await build(outputPath);
      await (workerCompile ?? compileDriveWorker)(outputPath);
    }
    return;
  }
  if (assetsPath == null) {
    throw const FormatException('--assets is required for a branded build');
  }
  final config = await loadExternalProductConfig(profilePath);
  // gh-2608: every --ext manifest is validated with the SDK parser BEFORE
  // any output is written (and before Flutter runs) — invalid input fails
  // the build, never silently drops (same discipline as the drive block).
  final extensions = await validateProductExtensions(extDirs);
  final assets = await validateProductAssets(config, assetsPath);
  if (baseHref != null &&
      !RegExp(r'^/(?:[A-Za-z0-9._~-]+/)*$').hasMatch(baseHref)) {
    throw const FormatException(
      '--base-href must be an absolute path ending in /',
    );
  }
  if (validateOnly) {
    stdout.writeln('valid product profile: ${config.productId}');
    return;
  }

  final output = Directory(outputPath).absolute;
  output.parent.createSync(recursive: true);
  final publicationId = DateTime.now().microsecondsSinceEpoch;
  final staging = Directory('${output.path}.staging-$publicationId');
  final backup = Directory('${output.path}.backup-$publicationId');
  if (staging.existsSync()) staging.deleteSync(recursive: true);
  try {
    await build(staging.path);
    stageBrandedShell(
      stagingPath: staging.path,
      config: config,
      assets: assets,
    );
    stageProductExtensions(
      stagingPath: staging.path,
      extensions: extensions,
      sourceRef: config.productId,
    );
    if (baseHref != null) {
      _stageBaseHref(staging.path, baseHref);
    }
    await (workerCompile ?? compileDriveWorker)(staging.path);
    final hadOutput = output.existsSync();
    if (hadOutput) output.renameSync(backup.path);
    try {
      if (finalRename == null) {
        staging.renameSync(output.path);
      } else {
        finalRename(staging, output.path);
      }
    } catch (_) {
      // A failed rename can leave a partial destination. Never sacrifice the
      // sibling last-good build while removing it or restoring the backup.
      if (output.existsSync()) output.deleteSync(recursive: true);
      if (hadOutput && backup.existsSync()) backup.renameSync(output.path);
      rethrow;
    }
    // Keep the last-good sibling until the complete staged shell is published.
    if (hadOutput && backup.existsSync()) {
      backup.deleteSync(recursive: true);
    }
  } finally {
    if (staging.existsSync()) staging.deleteSync(recursive: true);
  }
}

Future<FaProductConfig> loadExternalProductConfig(String path) async {
  final file = File(path);
  if (!file.existsSync()) throw FormatException('profile not found: $path');
  final decoded = jsonDecode(await file.readAsString());
  if (decoded is! Map<String, Object?>) {
    throw const FormatException('product profile must be a JSON object');
  }
  // gh-2620 (AC2/I4): every `{"svg": …}` icon on rail app entries and
  // flutterApps is staged HERE — inline sources re-validate at the 4 KiB
  // budget, file sources are read and embedded as sanitized inline source.
  // A malformed icon fails the BUILD with the offending reason; no
  // unvalidated SVG bytes ever reach product_config.js or the runtime.
  _stagePanelSvgIcons(decoded, File(file.path).parent.path);
  // gh-258: a DECLARED-but-invalid drive block fails the branded build
  // (and validate-only) BEFORE Flutter runs — a host that declares drive
  // must not ship without it, and the alternative (emit nothing + warning)
  // is exactly the silent drop that produced gh-2567 and this issue. This
  // strictness is build-time only: FaProductConfig.fromJson keeps its
  // runtime parse-or-drop semantics (a tampered block drops with a
  // fa.product warning, boot proceeds) and desktop reads product.json
  // directly, unchanged.
  _validateDriveBlock(decoded['drive']);
  // gh-2647: same strictness for the gh-2618 `driveSync:` block — a
  // DECLARED-but-invalid block fails the branded build (and validate-only)
  // BEFORE Flutter runs. The emitter serializes the parsed config back
  // into product_config.{json,js}; warning-and-dropping here would ship a
  // web product whose Files = Drive sync silently never wires (the exact
  // production failure this issue fixes).
  _validateDriveSyncBlock(decoded['driveSync']);
  return FaProductConfig.fromJson(
    decoded,
    onWarning: (message) => stderr.writeln('warning: $message'),
  );
}

/// Strict build-time shape check for a DECLARED `drive:` block (gh-258
/// AC4). The accepted shape is the gh-2573 v4 contract:
/// `{provider: "jsr", extensionId, cacheBudgetBytes}` — nothing else
/// ships, and no endpoint, URL or credential can ride the block (the
/// extension owns its provider configuration; the harness never learns a
/// drive endpoint).
void _validateDriveBlock(Object? node) {
  if (node == null) return;
  if (node is! Map) {
    throw const FormatException(
      'product drive must be a map: '
      '{provider: "jsr", extensionId, cacheBudgetBytes}',
    );
  }
  final provider = node['provider'];
  const jsr = FaDriveConfig.jsrProvider;
  if (provider != jsr) {
    throw FormatException(
      'product drive.provider must be "$jsr" '
      '(got: $provider) — only the JSR drive provider (gh-2573 v4) ships',
    );
  }
  final extensionId = node['extensionId'];
  if (extensionId is! String ||
      extensionId.isEmpty ||
      RegExp(r'[\x00-\x1f\x7f\s]').hasMatch(extensionId) ||
      extensionId.contains('://') ||
      _credentialShaped(extensionId)) {
    throw const FormatException(
      'product drive.extensionId must be a non-empty plain id — no '
      'whitespace, no URLs (://), no credentials',
    );
  }
  final budget = node['cacheBudgetBytes'];
  if (budget != null && (budget is! int || budget <= 0)) {
    throw const FormatException(
      'product drive.cacheBudgetBytes must be a positive integer '
      '(bytes); omit it for the default',
    );
  }
}

/// Strict build-time shape check for a DECLARED `driveSync:` block
/// (gh-2647, mirroring [_validateDriveBlock]). The accepted shape is the
/// gh-2618 public contract: `{endpoint: https://…, mode: lazy|eager,
/// cacheBudgetBytes, maxFileBytes}` — the endpoint MUST be HTTPS (the
/// FaDriveSyncConfig exfiltration gate), the mode only the two named
/// values, and the budgets positive integers. Anything a declared block
/// gets wrong is a build failure, not a runtime drop: the web runtime
/// reads ONLY the emitted profile, so dropping a bad block here would
/// silently ship a sync-less product.
void _validateDriveSyncBlock(Object? node) {
  if (node == null) return;
  if (node is! Map) {
    throw const FormatException(
      'product driveSync must be a map: '
      '{endpoint: "https://…", mode: "lazy"|"eager", '
      'cacheBudgetBytes, maxFileBytes}',
    );
  }
  final endpoint = node['endpoint'];
  final uri = endpoint is String ? Uri.tryParse(endpoint) : null;
  if (uri == null || uri.scheme != 'https') {
    throw FormatException(
      'product driveSync.endpoint must be an HTTPS endpoint '
      '(got: $endpoint) — cleartext endpoints never ship',
    );
  }
  final mode = node['mode'];
  if (mode != null && mode != 'lazy' && mode != 'eager') {
    throw FormatException(
      'product driveSync.mode must be "lazy" or "eager" (got: $mode) '
      '— omit it for the lazy default',
    );
  }
  for (final key in const ['cacheBudgetBytes', 'maxFileBytes']) {
    final budget = node[key];
    if (budget != null && (budget is! int || budget <= 0)) {
      throw FormatException(
        'product driveSync.$key must be a positive integer (bytes); '
        'omit it for the default',
      );
    }
  }
}

/// gh-2620 staging pass: walks `rail` app entries and `flutterApps`,
/// resolving each `{"svg": …}` icon. Inline data-URI sources validate at
/// the 4 KiB budget; anything else is a staged file path resolved next to
/// the profile (escaping paths are rejected) whose source is sanitized at
/// the 64 KiB / 2 000-node build budget. The entry's icon is REPLACED with
/// the sanitized inline source, so the emitted profile never carries a
/// path or unvalidated bytes (I4). Any violation throws [FormatException]
/// with the offending reason — the build fails before Flutter runs.
void _stagePanelSvgIcons(Map<String, Object?> profile, String profileDir) {
  void stageIcon(Map<Object?, Object?> entry, String what) {
    final icon = entry['icon'];
    if (icon is! Map) return;
    final svg = icon['svg'];
    if (svg is! String) return;
    final source = svg.trim();
    if (source.isEmpty) {
      throw FormatException('product $what svg icon source is empty');
    }
    final sanitized = source.startsWith('data:')
        ? _sanitizeInline(source, what)
        : _readStagedSvg(source, profileDir, what);
    entry['icon'] = {'svg': sanitized};
  }

  final rail = profile['rail'];
  if (rail is List) {
    for (final entry in rail) {
      if (entry is Map && entry['type'] == 'app') {
        stageIcon(entry, 'rail app "${entry['id']}"');
      }
    }
  }
  final flutterApps = profile['flutterApps'];
  if (flutterApps is List) {
    for (final entry in flutterApps) {
      if (entry is Map) stageIcon(entry, 'flutterApp "${entry['id']}"');
    }
  }
}

/// Reads a staged svg file next to the profile. Paths must stay INSIDE the
/// profile directory (no absolute paths, no `..` escapes) and end in
/// `.svg`; the source re-validates at the build budget (64 KiB / 2 000
/// nodes / the gh-2620 rejection rules).
String _sanitizeInline(String source, String what) {
  try {
    return FaProductSvgIcon.sanitize(source);
  } on FaProductSvgIconException catch (error) {
    throw FormatException('product $what svg icon rejected: ${error.reason}');
  }
}

String _readStagedSvg(String path, String profileDir, String what) {
  if (path.contains('..') || File(path).isAbsolute) {
    throw FormatException(
      'product $what svg icon path must stay inside the profile directory: '
      '$path',
    );
  }
  if (!path.toLowerCase().endsWith('.svg')) {
    throw FormatException('product $what svg icon path must end in .svg');
  }
  final file = File('$profileDir/$path');
  if (!file.existsSync()) {
    throw FormatException('product $what svg icon file not found: $path');
  }
  final source = file.readAsStringSync();
  try {
    return FaProductSvgIcon.sanitize(source, inline: false);
  } on FaProductSvgIconException catch (error) {
    throw FormatException('product $what svg icon rejected: ${error.reason}');
  }
}

/// Common secret-token shapes a host must not smuggle through
/// [FaDriveConfig.extensionId] (case-insensitive prefix scan).
bool _credentialShaped(String value) {
  const prefixes = [
    'sk-',
    'ghp_',
    'github_pat_',
    'gitlab-',
    'glpat-',
    'akia',
    'xoxb',
    'xoxp',
    'xoxa',
    'aiza',
    'bearer ',
    '[redacted',
  ];
  final lowered = value.toLowerCase();
  return prefixes.any(lowered.startsWith);
}

final class ValidatedProductAssets {
  const ValidatedProductAssets(this.root, this.files);

  final Directory root;
  final Map<String, File> files;

  File required(String slot) {
    final file = files[slot];
    if (file == null) throw FormatException('missing brand asset: $slot');
    return file;
  }
}

/// One validated `--ext` product extension (gh-2608): its parser-approved
/// manifest and every source file (relative path → file) the build stages
/// byte-for-byte.
final class ValidatedProductExtension {
  const ValidatedProductExtension(this.manifest, this.files);

  final ExtensionManifest manifest;
  final Map<String, File> files;

  /// Manifest-declared extension name (the staged directory name).
  String get name => manifest.name;
}

/// Validates every `--ext` directory BEFORE anything is written (gh-2608
/// AC2, E1, E6, E8): the dir must exist and carry a `manifest.json` that
/// the SDK parser accepts (its message fails the build verbatim), two dirs
/// may not stage the same extension name, a source dir may not carry its
/// own `trust.json` (the build derives it), and no staged byte may be
/// token-shaped (AC7 — a staged file never carries a secret).
Future<List<ValidatedProductExtension>> validateProductExtensions(
  List<String> dirs,
) async {
  if (dirs.isEmpty) return const [];
  final byName = <String, ValidatedProductExtension>{};
  for (final dirPath in dirs) {
    final dir = Directory(dirPath).absolute;
    if (!dir.existsSync()) {
      throw FormatException('extension directory not found: $dirPath');
    }
    final manifestFile = File('${dir.path}/manifest.json');
    if (!manifestFile.existsSync()) {
      throw FormatException('missing manifest.json in extension dir: $dirPath');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(await manifestFile.readAsString());
    } on FormatException catch (error) {
      throw FormatException(
        'invalid manifest.json in extension dir $dirPath: '
        '${error.message}',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw FormatException(
        'invalid manifest.json in extension dir $dirPath: '
        'manifest must be a JSON object',
      );
    }
    ExtensionManifest manifest;
    try {
      manifest = ExtensionManifest.fromJson(decoded);
    } on ExtManifestException catch (error) {
      throw FormatException(
        'invalid manifest.json in extension dir $dirPath: '
        '${error.problems.join('; ')}',
      );
    }
    if (byName.containsKey(manifest.name)) {
      throw FormatException(
        'duplicate extension name "${manifest.name}": '
        '${byName[manifest.name]!.files.keys.first} and $dirPath both '
        'declare it',
      );
    }
    final files = <String, File>{};
    _collectExtensionFiles(dir, dir, files);
    if (files.containsKey('trust.json')) {
      throw FormatException(
        'extension dir $dirPath must not contain its own trust.json — '
        'the build derives it from the manifest capabilities (gh-2608)',
      );
    }
    for (final entry in files.entries) {
      final shaped = _tokenShaped(
        utf8.decode(await entry.value.readAsBytes(), allowMalformed: true),
      );
      if (shaped != null) {
        throw FormatException(
          'token-shaped string in extension "${manifest.name}" '
          '(${entry.key} in $dirPath): $shaped — a staged file never '
          'carries a secret (gh-2608 AC7); remove it or ship the value '
          'through a connection instead',
        );
      }
    }
    byName[manifest.name] = ValidatedProductExtension(manifest, files);
  }
  final extensions = byName.values.toList()
    ..sort((a, b) => a.name.compareTo(b.name));
  return extensions;
}

/// Stages the validated extensions into the web output (gh-2608 AC1):
/// `ext/<name>/` byte-copies (extra files included, never pruned), one
/// derived `trust.json` per extension — the manifest capability snapshot
/// with `ExtTrustSource.product` (the host that builds the product is the
/// trust boundary) — and the `ext/ext_manifest.json` index. Exported for
/// deterministic script tests.
void stageProductExtensions({
  required String stagingPath,
  required List<ValidatedProductExtension> extensions,
  String? sourceRef,
  DateTime? grantedAt,
}) {
  if (extensions.isEmpty) return;
  final root = Directory('$stagingPath/ext')..createSync(recursive: true);
  final index = <Map<String, Object?>>[];
  for (final extension in extensions) {
    final name = extension.name;
    final dir = Directory('${root.path}/$name')..createSync(recursive: true);
    final contents = <String, List<int>>{};
    for (final rel in extension.files.keys.toList()..sort()) {
      final target = File('${dir.path}/$rel');
      target.parent.createSync(recursive: true);
      extension.files[rel]!.copySync(target.path);
      contents[rel] = target.readAsBytesSync();
    }
    final trust = TrustRecord(
      source: ExtTrustSource.product,
      sourceRef: sourceRef ?? 'product',
      contentSha256: stagedExtContentHashBytes(contents),
      capabilities: extension.manifest.capabilities.toJson(),
      grantedAt: grantedAt ?? DateTime.now().toUtc(),
    );
    File('${dir.path}/trust.json').writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(trust.toJson())}\n',
    );
    index.add({'name': name, 'version': extension.manifest.version});
  }
  File('${root.path}/ext_manifest.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert({'schemaVersion': 1, 'extensions': index})}\n',
  );
}

/// The pinned content hash over staged extension files: sha256 hex of, for
/// each rel-path sorted lexicographically, `utf8(path) + 0x00 + <raw
/// bytes>` concatenated (the [extContentHash] layout with raw bytes so
/// binary staged assets hash truthfully).
String stagedExtContentHash(Map<String, String> files) =>
    stagedExtContentHashBytes({
      for (final entry in files.entries) entry.key: utf8.encode(entry.value),
    });

String stagedExtContentHashBytes(Map<String, List<int>> files) {
  final bytes = <int>[];
  for (final path in files.keys.toList()..sort()) {
    bytes.addAll(utf8.encode(path));
    bytes.add(0x00);
    bytes.addAll(files[path]!);
  }
  return sha256.convert(bytes).toString();
}

/// Token shapes a staged extension file must never carry (gh-2608 AC7, the
/// #258 scan discipline): a `bearer ` credential prefix or a JWT-like
/// `eyJ` base64url segment. Returns the matched shape for the error text.
String? _tokenShaped(String text) {
  if (RegExp('bearer\\s', caseSensitive: false).hasMatch(text)) {
    return 'a "Bearer " credential prefix';
  }
  if (RegExp(r'eyJ[A-Za-z0-9_=-]{16,}').hasMatch(text)) {
    return 'a JWT-like eyJ segment';
  }
  return null;
}

void _collectExtensionFiles(
  Directory root,
  Directory dir,
  Map<String, File> into,
) {
  for (final entity in dir.listSync()) {
    if (entity is Directory) {
      _collectExtensionFiles(root, entity, into);
    } else if (entity is File) {
      final rel = entity.path.substring(root.path.length + 1);
      into[rel] = entity;
    }
  }
}

Future<ValidatedProductAssets> validateProductAssets(
  FaProductConfig config,
  String assetsPath,
) async {
  final root = Directory(assetsPath).absolute;
  if (!root.existsSync()) throw FormatException('asset directory not found');
  final files = <String, File>{};
  for (final entry in config.brandAssets.entries) {
    final file = File('${root.path}/${entry.value}').absolute;
    if (!_inside(root, file) || !file.existsSync()) {
      throw FormatException('brand asset missing: ${entry.key}');
    }
    final length = await file.length();
    if (length == 0) throw FormatException('empty asset: ${entry.key}');
    if (entry.key != 'favicon') {
      final expected = switch (entry.key) {
        'icon192' || 'maskable192' => 192,
        'icon512' || 'maskable512' => 512,
        _ => null,
      };
      await _validatePng(file, entry.key, expected);
    }
    files[entry.key] = file;
  }
  // These slots make a branded shell complete; maskable icons fall back to
  // the regular artwork when the host does not supply separate versions.
  for (final slot in ['icon192', 'icon512', 'favicon', 'splash']) {
    if (!files.containsKey(slot)) {
      throw FormatException('required brand asset slot: $slot');
    }
  }
  return ValidatedProductAssets(root, files);
}

bool _inside(Directory root, File file) {
  final rootPath = root.resolveSymbolicLinksSync();
  final parent = file.parent.resolveSymbolicLinksSync();
  return parent == rootPath || parent.startsWith('$rootPath/');
}

Future<void> _validatePng(File file, String slot, int? expectedSize) async {
  final bytes = await file.readAsBytes();
  const signature = [137, 80, 78, 71, 13, 10, 26, 10];
  if (bytes.length < 45) throw FormatException('invalid PNG: $slot');
  for (var i = 0; i < signature.length; i++) {
    if (bytes[i] != signature[i]) {
      throw FormatException('invalid PNG signature: $slot');
    }
  }
  // IHDR dimensions + an IEND trailer. This deliberately does not decode or
  // trust SVG/HTML as trusted application markup.
  final width = _uint32(bytes, 16);
  final height = _uint32(bytes, 20);
  if (width < 1 || height < 1 || width != height) {
    throw FormatException('brand PNG must be square: $slot');
  }
  if (expectedSize != null && width != expectedSize) {
    throw FormatException('$slot must be ${expectedSize}x$expectedSize');
  }
  if (ascii.decode(bytes.sublist(bytes.length - 8, bytes.length - 4)) !=
      'IEND') {
    throw FormatException('truncated PNG: $slot');
  }
}

int _uint32(List<int> bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];

/// Fully stages a built shell. Exported for deterministic script tests; no
/// Flutter invocation or live backend is needed to verify the transformation.
void stageBrandedShell({
  required String stagingPath,
  required FaProductConfig config,
  required ValidatedProductAssets assets,
}) {
  if (config.isStock) {
    throw ArgumentError('stock Fa must use the unmodified build path');
  }
  final root = Directory(stagingPath);
  final namespace = config.storageNamespace(config.storageSchemaVersion)!;
  final index = File('${root.path}/index.html');
  var html = index.readAsStringSync();
  html = html.replaceFirst(
    RegExp(r'<title>.*?</title>', dotAll: true),
    '<title>${_html(config.displayName)}</title>',
  );
  html = html.replaceFirst(
    RegExp(r'<meta name="description" content="[^"]*">'),
    '<meta name="description" content="${_html(config.description)}">',
  );
  html = html.replaceFirst(
    RegExp(r'<meta name="apple-mobile-web-app-title" content="[^"]*">'),
    '<meta name="apple-mobile-web-app-title" content="${_html(config.displayName)}">',
  );
  const productScript = '<script src="product_config.js"></script>';
  if (!html.contains(productScript)) {
    if (!html.contains('<script src="fs_store.js"></script>')) {
      throw const FormatException('stock fs_store bootstrap marker missing');
    }
    html = html.replaceFirst(
      '<script src="fs_store.js"></script>',
      '$productScript\n  <script src="fs_store.js"></script>',
    );
  }
  const splashMarker = '<img id="fa-product-splash"';
  const brandedSplash =
      '<img id="fa-product-splash" src="splash.png" alt="" '
      'style="position:fixed;inset:0;margin:auto;max-width:40vmin;z-index:9999;pointer-events:none">'
      '\n  <script>window.addEventListener("flutter-first-frame",function(){'
      'var s=document.getElementById("fa-product-splash");if(s)s.remove();});</script>';
  // Match the outer closing div by indentation so nested SVG/label elements do
  // not truncate removal and leave stock markup visible above the branded art.
  final stockSplash = RegExp(
    r'^([ \t]*)<div\b(?=[^>]*\bid="fah-splash")[^>]*>.*?^\1</div>[ \t]*(?:\r?\n)?',
    multiLine: true,
    dotAll: true,
  );
  html = html.replaceFirst(stockSplash, '');
  if (html.contains('id="fah-splash"')) {
    throw const FormatException('stock splash could not be removed');
  }
  if (!html.contains(splashMarker)) {
    html = html.replaceFirst('<body>', '<body>\n  $brandedSplash');
  }
  const brandedIcon = '<link rel="icon" type="image/png" href="favicon.png"/>';
  final primaryIcon = RegExp(r'<link\b(?=[^>]*\brel="icon")[^>]*>');
  if (primaryIcon.hasMatch(html)) {
    html = html.replaceFirst(primaryIcon, brandedIcon);
  } else {
    html = html.replaceFirst('</head>', '  $brandedIcon\n</head>');
  }
  index.writeAsStringSync(html);

  final profileScript = jsonEncode(
    _publicProfile(config),
  ).replaceAll('<', '\\u003c').replaceAll('>', '\\u003e');
  File('${root.path}/product_config.js').writeAsStringSync(
    'window.__faProductProfile = $profileScript;\n'
    'window.__faProductStorageNamespace = ${jsonEncode(namespace)};\n',
  );
  File('${root.path}/product_config.json').writeAsStringSync(
    const JsonEncoder.withIndent('  ').convert(_publicProfile(config)),
  );
  File('${root.path}/manifest.json').writeAsStringSync(
    const JsonEncoder.withIndent('  ').convert(_manifest(config)),
  );
  final iconTargets = {
    'icon192': 'icons/Icon-192.png',
    'icon512': 'icons/Icon-512.png',
    'maskable192': 'icons/Icon-maskable-192.png',
    'maskable512': 'icons/Icon-maskable-512.png',
  };
  for (final entry in iconTargets.entries) {
    final source =
        assets.files[entry.key] ??
        assets.required(entry.key == 'maskable192' ? 'icon192' : 'icon512');
    source.copySync('${root.path}/${entry.value}');
  }
  assets.required('favicon').copySync('${root.path}/favicon.png');
  assets.required('splash').copySync('${root.path}/splash.png');
  _dropServiceWorkerRegistration(root);
  _namespaceServiceWorker(root, namespace, 'fa-product:${config.productId}:');
}

/// Drops the deprecated `serviceWorkerSettings` block from the generated
/// `flutter_bootstrap.js`.
///
/// Flutter 3.50's default (`--pwa-strategy=offline-first`) still asks the
/// loader to register `flutter_service_worker.js` on every load, while the
/// worker it generates is a KILL SWITCH: `activate` unregisters itself and
/// calls `client.navigate(client.url)` on every window. Each reload
/// registers it again, so the page boot-loops until the unregistration
/// finally wins (AIN HAR 2026-12-28: 13 navigations in 3.6 s per open).
/// The kill switch only exists to evict an OLD caching worker, and a
/// browser re-checks an already-registered worker on its own — so removing
/// the registration keeps that repair path and ends the reload loop.
void _dropServiceWorkerRegistration(Directory root) {
  final file = File('${root.path}/flutter_bootstrap.js');
  if (!file.existsSync()) return;
  final source = file.readAsStringSync();
  if (!source.contains('serviceWorkerSettings')) return;
  final stripped = source.replaceFirst(
    RegExp(r'serviceWorkerSettings:\s*\{\s*'
        r'serviceWorkerVersion:\s*"[^"]*"[^}]*\}\s*,?\s*'),
    '',
  );
  if (stripped == source) {
    throw const FormatException(
      'unrecognized Flutter bootstrap service-worker block',
    );
  }
  file.writeAsStringSync(stripped);
}

void _stageBaseHref(String stagingPath, String baseHref) {
  final index = File('$stagingPath/index.html');
  final html = index.readAsStringSync();
  final marker = RegExp(r'<base href="[^"]*">');
  if (marker.allMatches(html).length != 1) {
    throw const FormatException('expected exactly one HTML base href');
  }
  index.writeAsStringSync(html.replaceFirst(marker, '<base href="$baseHref">'));
}

Map<String, Object?> _publicProfile(FaProductConfig config) => {
  'productId': config.productId,
  'displayName': config.displayName,
  'description': config.description,
  // Public runtime URLs, never the host's external source paths. Every one
  // of these files is emitted below (maskable slots use regular art fallback).
  'brandAssets': const {
    'icon192': 'icons/Icon-192.png',
    'icon512': 'icons/Icon-512.png',
    'maskable192': 'icons/Icon-maskable-192.png',
    'maskable512': 'icons/Icon-maskable-512.png',
    'favicon': 'favicon.png',
    'splash': 'splash.png',
  },
  'themePackId': config.themePackId,
  'themePack': config.themePack,
  'authEndpoint': config.authEndpoint?.toString(),
  'apiEndpoint': config.apiEndpoint?.toString(),
  'driveEndpoint': config.driveEndpoint?.toString(),
  'sessionEndpoint': config.sessionEndpoint?.toString(),
  'oauthCallback': config.oauthCallback?.toString(),
  'defaultProviderKey': config.defaultProviderKey,
  'localeStorageKey': config.localeStorageKey,
  'legalLinks': {
    for (final entry in config.legalLinks.entries)
      entry.key: entry.value.toString(),
  },
  if (config.headerLinks.isNotEmpty)
    'headerLinks': [
      for (final link in config.headerLinks)
        {'label': link.label, 'url': link.url.toString(), 'icon': link.icon},
    ],
  // gh-2567: the rail + brand.logoClick ride the emitted profile exactly
  // like headerLinks — the web runtime reads ONLY this profile, so omitting
  // them silently reverts the wide layout to the header contract (with no
  // product navigation at all once a host drops headerLinks for the rail).
  // Stock defaults stay absent to keep stock profiles byte-stable: `rail`
  // only when declared (an empty list is a declared product-only rail) and
  // `brand` only when the logo click is not the stock `chat`.
  if (config.rail != null)
    'rail': [
      for (final entry in config.rail!)
        switch (entry) {
          FaProductRailBrand() => {'type': 'brand'},
          FaProductRailSessionFilters() => {'type': 'sessionFilters'},
          FaProductRailBalance balance => {
            'type': 'balance',
            'title': ?balance.title,
            'icon': ?balance.icon,
            'topUpUrl': balance.topUpUrl.toString(),
            'appId': ?balance.appId,
          },
          FaProductRailLink() => {
            'type': 'link',
            'label': entry.label,
            'url': entry.url.toString(),
            'icon': entry.icon,
          },
          // gh-2620: app entries carry their (already staged) icon; the
          // svg source embedded here is the sanitized one (I4).
          FaProductRailApp app => {
            'type': 'app',
            'id': app.appId,
            'title': ?app.title,
            if (app.dock != FaProductPanelDock.auto) 'dock': app.dock.name,
            if (app.present) 'present': true,
            if (app.icon case final icon?)
              'icon': switch (icon) {
                FaProductMaterialIcon(:final name) => name,
                FaProductSvgIconRef(:final source) => {'svg': source},
              },
          },
        },
    ],
  if (config.bundledApps.isNotEmpty) 'bundledApps': config.bundledApps,
  // gh-2620: embedded Flutter modules are build-time declarations; the
  // declared shape rides the runtime profile verbatim. Stock (empty) stays
  // absent, and `panels` only when the product forces single mode (I2).
  if (config.flutterApps.isNotEmpty)
    'flutterApps': [
      for (final app in config.flutterApps)
        {
          'id': app.id,
          'entry': app.entry,
          'title': app.title,
          if (app.icon case final icon?)
            'icon': switch (icon) {
              FaProductMaterialIcon(:final name) => name,
              FaProductSvgIconRef(:final source) => {'svg': source},
            },
          'docks': [for (final dock in app.docks) dock.name],
          if (app.permissions.isNotEmpty) 'permissions': app.permissions,
        },
    ],
  if (config.panelMode == FaProductPanelMode.single) 'panels': 'single',
  if (config.logoClick.kind == FaProductLogoClickKind.none)
    'brand': const {'logoClick': 'none'},
  if (config.logoClick.kind == FaProductLogoClickKind.url)
    'brand': {
      'logoClick': {'url': config.logoClick.url.toString()},
    },
  // gh-258: the drive block rides the emitted profile exactly like the
  // rail (gh-2567) — the web runtime reads ONLY this profile, so omitting
  // it silently reverts every web product to drive-less parity. The
  // validated block is serialized back to its public three-field shape;
  // the runtime re-parses it with the same FaDriveConfig.fromJson (one
  // parser, two readers, no second schema). Absent when undeclared so
  // stock and drive-less profiles stay byte-stable. A DECLARED-but-invalid
  // block never reaches here: loadExternalProductConfig fails the build
  // before Flutter runs.
  if (config.driveConfig != null)
    'drive': {
      'provider': FaDriveConfig.jsrProvider,
      'extensionId': config.driveConfig!.extensionId,
      'cacheBudgetBytes': config.driveConfig!.cacheBudgetBytes,
    },
  // gh-2647: the gh-2618 driveSync block rides the emitted profile with
  // the same one-parser-two-readers contract as the drive block above:
  // the validated config is serialized back to its public four-field
  // shape (the endpoint as its URI string, the mode by enum name) and the
  // web runtime re-parses it with FaDriveSyncConfig.fromJson. Absent when
  // undeclared so stock and sync-less profiles stay byte-stable. A
  // DECLARED-but-invalid block never reaches here:
  // loadExternalProductConfig fails the build before Flutter runs.
  if (config.driveSyncConfig != null)
    'driveSync': {
      'endpoint': config.driveSyncConfig!.endpoint.toString(),
      'mode': config.driveSyncConfig!.mode.name,
      'cacheBudgetBytes': config.driveSyncConfig!.cacheBudgetBytes,
      'maxFileBytes': config.driveSyncConfig!.maxFileBytes,
    },
  if (config.driveAutoResolve) 'driveAutoResolve': true,
  'featureFlags': config.featureFlags.toList()..sort(),
  'driveAliases': config.driveAliases.toList()..sort(),
  'storageSchemaVersion': config.storageSchemaVersion,
  // The host-session bridge section (issue #2391) rides the public
  // runtime profile verbatim: it names WHERE the host page publishes a
  // scoped key, never a credential value.
  if (config.hostConnection != null)
    'hostConnection': _publicHostConnection(config.hostConnection!),
  if (config.providerCatalog != null) 'providerCatalog': config.providerCatalog,
  if (config.signInUrl != null) 'signInUrl': config.signInUrl.toString(),
  if (config.channels != null) 'channels': config.channels,
  if (config.themePicker != null) 'themePicker': config.themePicker,
  if (!config.wallpaperEnabled) 'wallpaperEnabled': false,
  if (config.themeDirection != null) 'themeDirection': config.themeDirection,
  // The agent identity + host web-tools gateway (gh-2391 addendum 9): the
  // web runtime reads ONLY this emitted profile, so dropping the keys here
  // silently reverts agentName to "Fa" and the tools to the stock chain.
  // Stock defaults stay absent to keep stock profiles byte-stable.
  if (config.agentName != 'Fa') 'agentName': config.agentName,
  if (config.webTools != null) 'tools': _publicWebTools(config.webTools!),
  if (config.providerKeyAllowlist.isNotEmpty ||
      config.providerKeyReadOnly.isNotEmpty)
    'providerKeys': {
      if (config.providerKeyAllowlist.isNotEmpty)
        'visible': config.providerKeyAllowlist.toList()..sort(),
      if (config.providerKeyReadOnly.isNotEmpty)
        'readOnly': config.providerKeyReadOnly.toList()..sort(),
    },
  if (config.customTools.isNotEmpty)
    'customTools': [
      for (final tool in config.customTools)
        {
          'name': tool.name,
          'description': tool.description,
          'module': tool.module,
          if (tool.discoveryHint != null) 'discoveryHint': tool.discoveryHint,
          'approvalTier': tool.approvalTier,
          'parameters': tool.parameters,
        },
    ],
};

/// The verbatim public form of the host web-tools endpoints (gh-2391
/// addendum 9 item 3): runtime urls, never credentials — the session key
/// rides the live bridge at call time.
Map<String, Object?> _publicWebTools(FaHostWebTools tools) => {
  if (tools.webSearchUrl != null)
    'webSearch': {'url': tools.webSearchUrl.toString()},
  if (tools.webFetchUrl != null)
    'webFetch': {'url': tools.webFetchUrl.toString()},
};

/// The verbatim public form of a validated [HostConnectionConfig].
Map<String, Object?> _publicHostConnection(HostConnectionConfig host) => {
  'name': host.name,
  'baseUrl': host.baseUrl.toString(),
  'sessionBridge': {
    'storage': host.sessionBridge.storage,
    'key': host.sessionBridge.key,
  },
  // The host-session adoption contract (gh-2657) rides the public
  // runtime profile verbatim: the web runtime reads ONLY the emitted
  // profile, so dropping the block here would leave the boot adoption
  // dead on web even when the product profile declares it (gh-2672).
  // Absent stays absent — stock profiles stay byte-stable.
  if (host.sessionAdopt != null)
    'sessionAdopt': {
      'storage': host.sessionAdopt!.storage,
      'accessKey': host.sessionAdopt!.accessKey,
      'refreshKey': host.sessionAdopt!.refreshKey,
    },
  'defaultModel': host.defaultModel,
  if (host.modelRoles.isNotEmpty)
    'modelRoles': Map<String, Object?>.of(host.modelRoles),
  if (host.mediaSlots.isNotEmpty)
    'mediaSlots': {
      for (final entry in host.mediaSlots.entries)
        entry.key: {
          'model': entry.value.model,
          if (entry.value.voice != null) 'voice': entry.value.voice,
          if (entry.value.wire != TranscriptionWire.whisperMultipart)
            'wire': entry.value.wire.wireName,
        },
    },
  if (host.quota != null)
    'quota': {
      'status': host.quota!.status,
      'errorCode': host.quota!.errorCode,
      if (host.quota!.url != null) 'url': host.quota!.url.toString(),
    },
};

Map<String, Object?> _manifest(FaProductConfig config) => {
  'name': config.displayName,
  'short_name': config.displayName,
  'start_url': '.',
  'display': 'standalone',
  'background_color': '#070a10',
  'theme_color': '#070a10',
  'description': config.description,
  'orientation': 'portrait-primary',
  'prefer_related_applications': false,
  'icons': [
    {'src': 'icons/Icon-192.png', 'sizes': '192x192', 'type': 'image/png'},
    {'src': 'icons/Icon-512.png', 'sizes': '512x512', 'type': 'image/png'},
    {
      'src': 'icons/Icon-maskable-192.png',
      'sizes': '192x192',
      'type': 'image/png',
      'purpose': 'maskable',
    },
    {
      'src': 'icons/Icon-maskable-512.png',
      'sizes': '512x512',
      'type': 'image/png',
      'purpose': 'maskable',
    },
  ],
};

void _namespaceServiceWorker(
  Directory root,
  String namespace,
  String productPrefix,
) {
  final file = File('${root.path}/flutter_service_worker.js');
  if (!file.existsSync()) {
    throw const FormatException('Flutter service worker missing');
  }
  var source = file.readAsStringSync();
  // Flutter's current no-op worker unregisters itself and owns no Cache
  // Storage entries. There is no cache namespace to rewrite in that shape.
  if (!source.contains('cacheName') &&
      !source.contains('CACHE_NAME') &&
      !source.contains('caches.delete') &&
      source.contains('registration.unregister')) {
    return;
  }
  final cache = jsonEncode('$namespace:web-app');
  final patterns = [
    RegExp(r"(cacheName\s*=\s*)'flutter-app'"),
    RegExp(r"(CACHE_NAME\s*=\s*)'flutter-app-cache'"),
  ];
  var replacements = 0;
  for (final pattern in patterns) {
    source = source.replaceAllMapped(pattern, (match) {
      replacements++;
      return '${match[1]}$cache';
    });
  }
  if (replacements != 1) {
    throw const FormatException(
      'unrecognized Flutter service-worker cache namespace seam',
    );
  }
  if (source.contains('caches.delete')) {
    final prefix = jsonEncode(productPrefix);
    var guards = 0;
    for (final pattern in [
      RegExp(r'if \(key !== cacheName\)'),
      RegExp(r'if \(key !== CACHE_NAME\)'),
    ]) {
      source = source.replaceAllMapped(pattern, (match) {
        guards++;
        return 'if (key !== ${pattern.pattern.contains('CACHE_NAME') ? 'CACHE_NAME' : 'cacheName'} && key.startsWith($prefix))';
      });
    }
    if (guards != 1) {
      throw const FormatException(
        'service worker could delete another product cache',
      );
    }
  }
  file.writeAsStringSync(source);
}

String _html(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');

/// Compiles the Drive sync Web Worker and places it next to drive_store.js.
Future<void> compileDriveWorker(String outputPath) async {
  final output = Directory(outputPath).absolute;
  final source = File('flutter_app/lib/workers/fah_runtime_worker.dart');
  if (!source.existsSync()) {
    throw const FormatException('Drive worker entrypoint missing');
  }
  final target = File('${output.path}/fah_drive_worker.js');
  final packages = await resolveDriveWorkerPackages();
  final ProcessResult result;
  try {
    result = await Process.run('dart', [
      'compile',
      'js',
      '-O2',
      '--packages=${packages.path}',
      '-o',
      target.path,
      source.path,
    ]);
  } finally {
    packages.dispose();
  }
  if (result.exitCode != 0) {
    throw ProcessException(
      'dart compile js',
      ['-O2', target.path],
      '${result.stdout}\n${result.stderr}',
      result.exitCode,
    );
  }
  const bootstrap =
      '// Drive worker bootstrap: dart2js refers to window, absent in a Worker.\n'
      'var window = self;\n'
      "importScripts('product_config.js', 'fs_store.js', 'drive_store.js');\n";
  target.writeAsStringSync(bootstrap + target.readAsStringSync());
  for (final extra in ['${target.path}.deps', '${target.path}.map']) {
    final file = File(extra);
    if (file.existsSync()) file.deleteSync();
  }
  if (!target.existsSync() || target.lengthSync() == 0) {
    throw const FormatException(
      'compiled Drive worker missing from web output',
    );
  }
  final built = target.readAsStringSync();
  if (!built.contains('importScripts(') || !built.contains('__fahDriveLoad')) {
    throw const FormatException('compiled Drive worker is incomplete');
  }
}

Future<void> _flutterBuild(String outputPath) async {
  final result = await Process.run('flutter', [
    'build',
    'web',
    '--output',
    outputPath,
  ], workingDirectory: 'flutter_app');
  if (result.exitCode != 0) {
    throw ProcessException(
      'flutter build web',
      [outputPath],
      '${result.stdout}\n${result.stderr}',
      result.exitCode,
    );
  }
}
