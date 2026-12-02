import 'dart:developer' as developer;

/// The product.json `drive:` block (gh-2573): a config-declared generic
/// HTTP backend. A host product with a contract-compatible backend supplies
/// endpoint URL templates + JSON field names — zero Dart code.
///
/// Parsing follows the gh-2567 profile conventions: malformed entries are
/// DROPPED with a warning (the drive feature stays hidden), never a
/// crashed boot. Credential-shaped fields are rejected earlier by the
/// profile's recursive secret scan.
final class FaDriveConfig {
  const FaDriveConfig._(this.baseUrl, this.paths, this._fieldNames);

  /// Resolved field mapping (defaults when the profile declares none).
  FaHttpDriveFieldNames get fieldNames =>
      _fieldNames ?? FaHttpDriveFieldNames.defaultsInstance;

  final FaHttpDriveFieldNames? _fieldNames;

  /// The only backend type the harness ships (v1).
  static const httpProvider = 'http';

  /// Parse-or-drop: returns null when the block is absent or malformed
  /// (warning emitted via [onWarning], or logged under `fa.product`).
  static FaDriveConfig? fromJson(
    Object? node, {
    void Function(String message)? onWarning,
  }) {
    void warn(String message) {
      if (onWarning != null) {
        onWarning(message);
      } else {
        developer.log(message, name: 'fa.product', level: 900);
      }
    }

    if (node == null) return null;
    if (node is! Map) {
      warn('product drive must be a map — ignoring the drive feature');
      return null;
    }
    final provider = node['provider'];
    if (provider != httpProvider) {
      warn(
        'product drive.provider must be "$httpProvider" '
        '(got: $provider) — ignoring the drive feature',
      );
      return null;
    }
    final baseUrl = _secureBaseUrl(node['baseUrl'], warn);
    if (baseUrl == null) return null;
    final paths = FaHttpDrivePaths.fromJson(node['paths'], warn);
    if (paths == null) return null;
    final fieldNames = node['fieldNames'] == null
        ? FaHttpDriveFieldNames.defaultsInstance
        : FaHttpDriveFieldNames.fromJson(node['fieldNames'], warn);
    return FaDriveConfig._(baseUrl, paths, fieldNames);
  }

  final Uri baseUrl;
  final FaHttpDrivePaths paths;

  static Uri? _secureBaseUrl(Object? value, void Function(String) warn) {
    if (value is! String || value.isEmpty) {
      warn('product drive.baseUrl must be an HTTPS URL — ignoring');
      return null;
    }
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !uri.hasScheme ||
        uri.host.isEmpty ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        uri.queryParameters.isNotEmpty) {
      warn('product drive.baseUrl is not a usable URL — ignoring');
      return null;
    }
    if (uri.scheme != 'https' &&
        !(uri.scheme == 'http' &&
            (uri.host == 'localhost' ||
                uri.host == '127.0.0.1' ||
                uri.host == '[::1]' ||
                uri.host == '::1'))) {
      warn('product drive.baseUrl must be HTTPS (or loopback dev) — ignoring');
      return null;
    }
    return uri;
  }
}

/// The eight endpoint path templates (required — a block missing any of
/// them is dropped with a warning). Templates are appended to
/// [FaDriveConfig.baseUrl]; `{id}`/`{revision}` placeholders in
/// `content`/`meta`/`versions`/`rename`/`delete` are substituted per call.
final class FaHttpDrivePaths {
  const FaHttpDrivePaths({
    required this.list,
    required this.upload,
    required this.content,
    required this.meta,
    required this.versions,
    required this.rename,
    required this.delete,
    required this.quota,
  });

  final String list;
  final String upload;
  final String content;
  final String meta;
  final String versions;
  final String rename;
  final String delete;
  final String quota;

  static const requiredKeys = [
    'list',
    'upload',
    'content',
    'meta',
    'versions',
    'rename',
    'delete',
    'quota',
  ];

  static FaHttpDrivePaths? fromJson(Object? node, void Function(String) warn) {
    if (node is! Map) {
      warn('product drive.paths must be a map — ignoring the drive feature');
      return null;
    }
    final values = <String, String>{};
    for (final key in requiredKeys) {
      final value = node[key];
      if (value is! String || !value.startsWith('/') || value.contains('?')) {
        warn(
          'product drive.paths.$key must be an absolute path template '
          'without query — ignoring the drive feature',
        );
        return null;
      }
      values[key] = value;
    }
    return FaHttpDrivePaths(
      list: values['list']!,
      upload: values['upload']!,
      content: values['content']!,
      meta: values['meta']!,
      versions: values['versions']!,
      rename: values['rename']!,
      delete: values['delete']!,
      quota: values['quota']!,
    );
  }
}

/// JSON field-name overrides for a contract-compatible backend whose
/// payload keys differ from the harness defaults. Unknown override keys
/// warn and are ignored (the default stays); values must be non-empty
/// plain keys.
final class FaHttpDriveFieldNames {
  FaHttpDriveFieldNames(Map<String, String> overrides)
    : _overrides = Map.unmodifiable(overrides);

  static const defaults = <String, String>{
    // list payload
    'items': 'items',
    'hasMore': 'hasMore',
    'total': 'total',
    // item object
    'id': 'id',
    'path': 'path',
    'name': 'name',
    'isFolder': 'isFolder',
    'size': 'size',
    'revision': 'revision',
    'sha256': 'sha256',
    'modifiedAt': 'modifiedAt',
    // openUpload response
    'uploadUrl': 'uploadUrl',
    'uploadId': 'uploadId',
    // quota payload
    'used': 'used',
    'limit': 'limit',
    // versions payload
    'versions': 'versions',
    'label': 'label',
    // conflict payload
    'currentRevision': 'currentRevision',
    // error envelope
    'error': 'error',
    'code': 'code',
    'maxBytes': 'maxBytes',
  };

  static const overridableKeys = {
    'items',
    'hasMore',
    'total',
    'id',
    'path',
    'name',
    'isFolder',
    'size',
    'revision',
    'sha256',
    'modifiedAt',
    'uploadUrl',
    'uploadId',
    'used',
    'limit',
    'versions',
    'label',
    'currentRevision',
    'error',
    'code',
    'maxBytes',
  };

  /// The default field mapping as a shared instance.
  static final defaultsInstance = FaHttpDriveFieldNames(const {});

  final Map<String, String> _overrides;

  String operator [](String key) => _overrides[key] ?? defaults[key]!;

  static FaHttpDriveFieldNames? fromJson(
    Object? node,
    void Function(String) warn,
  ) {
    if (node is! Map) {
      warn('product drive.fieldNames must be a map — using defaults');
      return null;
    }
    final overrides = <String, String>{};
    for (final entry in node.entries) {
      final key = entry.key;
      final value = entry.value;
      if (!overridableKeys.contains(key) ||
          value is! String ||
          value.isEmpty ||
          RegExp(r'[\x00-\x1f\x7f\s]').hasMatch(value)) {
        warn(
          'product drive.fieldNames.$key is not a usable field name — '
          'the harness default stays',
        );
        continue;
      }
      overrides[key] = value;
    }
    return FaHttpDriveFieldNames(overrides);
  }
}
