import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('FaHttpDrivePaths parsing', () {
    test('full drive block parses into the http config', () {
      final config = FaDriveConfig.fromJson(_driveBlock());
      expect(config, isNotNull);
      expect(config!.baseUrl.toString(), 'https://drive.example/v1');
      expect(config.paths.list, '/files');
      expect(config.paths.upload, '/files/upload');
      expect(config.fieldNames['items'], 'items');
    });

    test('missing drive block parses to null without warnings', () {
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson(null, onWarning: warnings.add);
      expect(config, isNull);
      expect(warnings, isEmpty);
    });

    test('non-http provider is dropped with a warning', () {
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson({
        ..._driveBlock(),
        'provider': 's3',
      }, onWarning: warnings.add);
      expect(config, isNull);
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('provider'));
    });

    test('insecure baseUrl is dropped with a warning', () {
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson(
        _driveBlock(baseUrl: 'http://drive.example/v1'),
        onWarning: warnings.add,
      );
      expect(config, isNull);
      expect(warnings, hasLength(1));
    });

    test('loopback http baseUrl is accepted for development', () {
      final config = FaDriveConfig.fromJson(
        _driveBlock(baseUrl: 'http://127.0.0.1:8080'),
      );
      expect(config, isNotNull);
    });

    test('missing paths key is dropped with a warning', () {
      final warnings = <String>[];
      final block = _driveBlock();
      (block['paths']! as Map<String, Object?>).remove('quota');
      final config = FaDriveConfig.fromJson(block, onWarning: warnings.add);
      expect(config, isNull);
      expect(warnings.single, contains('drive.paths.quota'));
    });

    test('path template without leading slash is dropped', () {
      final warnings = <String>[];
      final block = _driveBlock();
      (block['paths']! as Map<String, Object?>)['list'] = 'files';
      final config = FaDriveConfig.fromJson(block, onWarning: warnings.add);
      expect(config, isNull);
    });

    test('fieldNames overrides apply; unknown keys warn and keep defaults', () {
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson(
        _driveBlock(
          fieldNames: {
            'items': 'results',
            'currentRevision': 'revision_current',
            'nonsense': 'x',
            'id': '',
          },
        ),
        onWarning: warnings.add,
      );
      expect(config, isNotNull);
      expect(config!.fieldNames['items'], 'results');
      expect(config.fieldNames['currentRevision'], 'revision_current');
      expect(config.fieldNames['id'], 'id');
      expect(config.fieldNames['used'], 'used');
      expect(warnings, hasLength(2));
    });
  });

  group('FaProductConfig.driveEnabled (gh-2573)', () {
    test('stock Fa has no drive config and the feature is disabled', () {
      const config = FaProductConfig.stock;
      expect(config.driveConfig, isNull);
      expect(config.driveEnabled, isFalse);
    });

    test('profile with drive block + flag enables the feature', () {
      final config = FaProductConfig.fromJson(_profile());
      expect(config.driveConfig, isNotNull);
      expect(config.driveEnabled, isTrue);
    });

    test('flag without drive block keeps the feature hidden', () {
      final config = FaProductConfig.fromJson(_profile()..remove('drive'));
      expect(config.driveConfig, isNull);
      expect(config.driveEnabled, isFalse);
    });

    test('drive block without flag keeps the feature hidden', () {
      final config = FaProductConfig.fromJson(
        _profile(featureFlags: const ['cloudSync']),
      );
      expect(config.driveConfig, isNotNull);
      expect(config.driveEnabled, isFalse);
    });

    test('malformed drive block drops the feature with a warning', () {
      final warnings = <String>[];
      final config = FaProductConfig.fromJson(
        _profile()..['drive'] = {'provider': 'gdrive'},
        onWarning: warnings.add,
      );
      expect(config.driveConfig, isNull);
      expect(config.driveEnabled, isFalse);
      expect(warnings, isNotEmpty);
    });
  });

  group('DrivePaths validation (E1)', () {
    for (final entry in <String, String>{
      'absolute': '/docs/report.txt',
      'root': '/',
      'nested': '/a/b/c/d.txt',
    }.entries) {
      test('accepts ${entry.key}', () {
        expect(() => DrivePaths.validate(entry.value), returnsNormally);
      });
    }

    test('rejects relative path', () {
      expect(() => DrivePaths.validate('docs/x.txt'), throwsArgumentError);
    });

    test('rejects traversal segments', () {
      expect(() => DrivePaths.validate('/docs/../x'), throwsArgumentError);
      expect(() => DrivePaths.validate('/docs/./x'), throwsArgumentError);
    });

    test('rejects oversized segment', () {
      final long = 'a' * 256;
      expect(() => DrivePaths.validate('/$long'), throwsArgumentError);
      expect(() => DrivePaths.validate('/${'a' * 255}'), returnsNormally);
    });

    test('rejects oversized total path', () {
      final segments = List.generate(17, (_) => 's' * 240).join('/');
      expect(() => DrivePaths.validate('/$segments'), throwsArgumentError);
    });

    test('rejects over-deep folders', () {
      final deep = List.generate(65, (_) => 'd').join('/');
      expect(() => DrivePaths.validate('/$deep'), throwsArgumentError);
      final ok = List.generate(64, (_) => 'd').join('/');
      expect(() => DrivePaths.validate('/$ok'), returnsNormally);
    });

    test('rejects control characters and backslashes', () {
      expect(() => DrivePaths.validate('/a\nb'), throwsArgumentError);
      expect(() => DrivePaths.validate(r'/a\b'), throwsArgumentError);
    });

    test('join validates the composed path', () {
      expect(DrivePaths.join('/', 'a.txt'), '/a.txt');
      expect(DrivePaths.join('/docs', 'b.txt'), '/docs/b.txt');
      expect(() => DrivePaths.join('/docs', '../b.txt'), throwsArgumentError);
    });
  });
}

Map<String, Object?> _driveBlock({
  String baseUrl = 'https://drive.example/v1',
  Map<String, String>? fieldNames,
}) => {
  'provider': 'http',
  'baseUrl': baseUrl,
  'paths': {
    'list': '/files',
    'upload': '/files/upload',
    'content': '/files/{id}/content',
    'meta': '/files/{id}',
    'versions': '/files/{id}/versions',
    'rename': '/files/{id}/rename',
    'delete': '/files/{id}',
    'quota': '/storage/quota',
  },
  'fieldNames': fieldNames,
};

Map<String, Object?> _profile({
  List<Object?> featureFlags = const ['cloudSync', 'drive'],
}) => <String, Object?>{
  'productId': 'host-product',
  'displayName': 'Host Workspace',
  'driveEndpoint': 'https://drive.example/v1',
  'featureFlags': featureFlags,
  'drive': _driveBlock(),
};
