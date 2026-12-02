import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('FaDriveConfig v4 parsing (JSR extension seam)', () {
    test('full drive block parses into the jsr reference', () {
      final config = FaDriveConfig.fromJson(_driveBlock());
      expect(config, isNotNull);
      expect(config!.extensionId, 'example-drive');
      expect(config.cacheBudgetBytes, 123456789);
    });

    test('missing drive block parses to null without warnings', () {
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson(null, onWarning: warnings.add);
      expect(config, isNull);
      expect(warnings, isEmpty);
    });

    test('non-jsr provider is dropped with a warning', () {
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson({
        ..._driveBlock(),
        'provider': 'http',
      }, onWarning: warnings.add);
      expect(config, isNull);
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('provider'));
    });

    test('missing/empty extensionId is dropped with a warning', () {
      final warnings = <String>[];
      final block = _driveBlock()..remove('extensionId');
      final config = FaDriveConfig.fromJson(block, onWarning: warnings.add);
      expect(config, isNull);
      expect(warnings.single, contains('extensionId'));

      final warnings2 = <String>[];
      final config2 = FaDriveConfig.fromJson({
        ..._driveBlock(),
        'extensionId': '',
      }, onWarning: warnings2.add);
      expect(config2, isNull);
      expect(warnings2.single, contains('extensionId'));
    });

    test('cacheBudgetBytes defaults to the ≈200 MiB profile default', () {
      final config = FaDriveConfig.fromJson(
        _driveBlock()..remove('cacheBudgetBytes'),
      );
      expect(config!.cacheBudgetBytes, FaDriveConfig.defaultCacheBudgetBytes);
    });

    test('non-positive cacheBudgetBytes warns and keeps the default', () {
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson({
        ..._driveBlock(),
        'cacheBudgetBytes': 0,
      }, onWarning: warnings.add);
      expect(config, isNotNull);
      expect(config!.cacheBudgetBytes, FaDriveConfig.defaultCacheBudgetBytes);
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('cacheBudgetBytes'));
    });

    test('endpoint-shaped keys have NO meaning in v4 (they are ignored)', () {
      // The superseded v2 shape (baseUrl/paths/fieldNames) must not enable
      // anything: no field of the parsed config exposes an endpoint.
      final config = FaDriveConfig.fromJson({
        ..._driveBlock(),
        'baseUrl': 'https://drive.example',
        'paths': {'list': '/v1/files'},
      });
      expect(config, isNotNull);
      expect(config!.extensionId, 'example-drive');
    });

    test('non-map drive block is dropped with a warning', () {
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson('drive', onWarning: warnings.add);
      expect(config, isNull);
      expect(warnings, hasLength(1));
    });
  });

  group('doc example conformance (docs/product-cloud.md drive block)', () {
    // The documented example must parse CLEAN through the shipped parser —
    // the doc and the parser cannot drift apart again (the superseded v2
    // doc shipped a `?`-containing template the v2 parser itself rejected).
    test('the documented example parses through FaDriveConfig.fromJson', () {
      final doc = File('docs/product-cloud.md').readAsStringSync();
      final block = _extractDriveBlock(doc);
      expect(
        block,
        isNotNull,
        reason:
            'docs/product-cloud.md lost its '
            'drive example — fix the doc or this conformance test',
      );
      final warnings = <String>[];
      final config = FaDriveConfig.fromJson(block, onWarning: warnings.add);
      expect(
        warnings,
        isEmpty,
        reason: 'a documented example must parse clean',
      );
      expect(config, isNotNull);
      expect(config!.extensionId, isNotEmpty);
    });
  });

  group('FaProductConfig.driveEnabled (gh-2573)', () {
    test('stock Fa has no drive config and the feature is disabled', () {
      expect(FaProductConfig.stock.driveConfig, isNull);
      expect(FaProductConfig.stock.driveEnabled, isFalse);
    });

    test('profile with drive block + flag enables the feature', () {
      final profile = _profile({
        'drive': _driveBlock(),
        'featureFlags': ['drive'],
      });
      expect(profile.driveConfig, isNotNull);
      expect(profile.driveEnabled, isTrue);
    });

    test('flag without drive block keeps the feature hidden', () {
      expect(
        _profile({
          'featureFlags': ['drive'],
        }).driveEnabled,
        isFalse,
      );
    });

    test('drive block without flag keeps the feature hidden', () {
      expect(_profile({'drive': _driveBlock()}).driveEnabled, isFalse);
    });

    test('malformed drive block drops the feature with a warning', () {
      final warnings = <String>[];
      final profile = FaProductConfig.fromJson({
        'productId': 'acme',
        'displayName': 'Acme',
        'drive': {'provider': 'http'},
        'featureFlags': ['drive'],
      }, onWarning: warnings.add);
      expect(profile.driveEnabled, isFalse);
      expect(warnings, isNotEmpty);
    });
  });

  group('DrivePaths validation (E1)', () {
    final accepted = {
      'root': '/',
      'folder': '/docs',
      'file': '/docs/report.txt',
    };
    for (final entry in accepted.entries) {
      test('accepts ${entry.key}', () {
        expect(() => DrivePaths.validate(entry.value), returnsNormally);
      });
    }

    test('rejects relative path', () {
      expect(() => DrivePaths.validate('docs'), throwsArgumentError);
    });

    test('rejects traversal segments', () {
      expect(() => DrivePaths.validate('/docs/../etc'), throwsArgumentError);
    });

    test('rejects oversized segment', () {
      final long = 'a' * (DrivePaths.maxSegmentBytes + 1);
      expect(() => DrivePaths.validate('/$long'), throwsArgumentError);
    });

    test('rejects oversized total path', () {
      final segment = 'd' * 32;
      final path =
          '/${List.filled((DrivePaths.maxTotalBytes ~/ 33) + 2, segment).join('/')}';
      expect(() => DrivePaths.validate(path), throwsArgumentError);
    });

    test('rejects over-deep folders', () {
      final path = '/${List.filled(DrivePaths.maxDepth + 1, 'd').join('/')}';
      expect(() => DrivePaths.validate(path), throwsArgumentError);
    });

    test('rejects control characters and backslashes', () {
      expect(() => DrivePaths.validate('/do\ncs'), throwsArgumentError);
      expect(() => DrivePaths.validate(r'/docs\report'), throwsArgumentError);
    });

    test('join validates the composed path', () {
      expect(DrivePaths.join('/', 'a.txt'), '/a.txt');
      expect(DrivePaths.join('/docs', 'b.txt'), '/docs/b.txt');
      expect(() => DrivePaths.join('/', '..'), throwsArgumentError);
    });
  });
}

Map<String, Object?> _driveBlock() => <String, Object?>{
  'provider': 'jsr',
  'extensionId': 'example-drive',
  'cacheBudgetBytes': 123456789,
};

/// Extracts the `drive:` object from the product.json example fenced in
/// docs/product-cloud.md (the fence that teaches hosts how to wire the
/// drive feature).
Object? _extractDriveBlock(String doc) {
  for (final fence in RegExp(r'```json([^]*?)```').allMatches(doc)) {
    final decoded = jsonDecode(fence.group(1)!);
    if (decoded is Map && decoded['drive'] != null) return decoded['drive'];
  }
  return null;
}

FaProductConfig _profile(Map<String, Object?> extra) =>
    FaProductConfig.fromJson({
      'productId': 'acme',
      'displayName': 'Acme',
      ...extra,
    }, onWarning: (_) {});
